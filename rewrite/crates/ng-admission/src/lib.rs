//! The admission turn: a changeset evaluated into a proposal at one read point and committed;
//! a plan as the same with no commit; an approval as an evaluation kept for later; request IDs;
//! the bootstrap entry.
//!
//! One turn runs at a time. A turn reads the store at its latest point, evaluates off the async
//! threads, and commits with that point's `change` as its base, so a proposal evaluated against
//! a store that moved is refused by the applier (`FailedStale`) and evaluated again. Admission
//! reaches the store only through the trait, boxed by `Admission::open`, the one public item
//! with a store type parameter; no public item returns a reader.
#![forbid(unsafe_code)]

mod canon;
mod eval;

use eval::{Changeset, Evaluation, Ids};
use ng_authz::{Caller, Catalog, Reply, hidden, id_text, ix, parse_id, refusal};
use ng_kinds::{Seed, Value, encode, kind_kind};
use ng_model::{Body, Budget, Caller as ReadCaller, Class, Committed, Fields, Gen, Hash, Id, Index, Op, Proposal, Request, RowOp, Verdict};
use ng_storeapi::{Reader, Store, StoreError};
use serde::Deserialize;
use serde_json::{Map, Value as Json, json};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::future::Future;
use std::io::Read;
use std::pin::Pin;
use std::sync::Arc;

type Fut<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

const BUDGET: Budget = Budget { caller: ReadCaller::System, millis: 5000 };
/// How many times a turn evaluates again after the store moved under it.
const TRIES: usize = 5;

trait Engine: Send + Sync + 'static {
    fn latest(&self) -> Fut<'_, Result<Box<dyn Reader>, StoreError>>;
    fn commit(&self, p: Proposal) -> Fut<'_, Result<Committed, StoreError>>;
    fn now(&self) -> (i64, i64);
}

struct Boxed<S: Store>(Arc<S>);

impl<S: Store> Engine for Boxed<S> {
    fn latest(&self) -> Fut<'_, Result<Box<dyn Reader>, StoreError>> {
        Box::pin(async move { self.0.read_latest(BUDGET).await.map(|r| Box::new(r) as Box<dyn Reader>) })
    }

    fn commit(&self, p: Proposal) -> Fut<'_, Result<Committed, StoreError>> {
        Box::pin(self.0.commit(p))
    }

    fn now(&self) -> (i64, i64) {
        self.0.now()
    }
}

/// Fresh identities: 48 bits of the store's commit time in milliseconds, then random bits, laid
/// out as a version 7 UUID.
struct Fresh {
    ms: i64,
}

impl Ids for Fresh {
    fn fresh(&mut self) -> Id {
        let mut b = [0u8; 16];
        // A machine without /dev/urandom cannot run admission; the bytes stay zero and the
        // applier refuses the repeat by FailedIdentity.
        let _ = std::fs::File::open("/dev/urandom").and_then(|mut f| f.read_exact(&mut b));
        let ms = self.ms.to_be_bytes();
        b[..6].copy_from_slice(&ms[2..8]);
        b[6] = 0x70 | (b[6] & 0x0f);
        b[8] = 0x80 | (b[8] & 0x3f);
        Id(b)
    }
}

/// A request's body.
#[derive(Clone, Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Input {
    tenant: String,
    #[serde(default)]
    request_id: Option<String>,
    #[serde(default)]
    changeset: Option<Json>,
    #[serde(default)]
    approval: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Mode {
    Apply,
    Plan,
    Approve,
}

impl Mode {
    fn op(self) -> &'static str {
        match self {
            Mode::Apply => "apply",
            Mode::Plan => "plan",
            Mode::Approve => "approve",
        }
    }
}

/// What a turn's evaluation ends in: an answer, or a proposal to commit and the reply it gets
/// once applied (without its index, which the commit gives).
enum Step {
    Answer(Reply),
    Commit { proposal: Box<Proposal>, reply: Json },
}

struct Inner {
    engine: Box<dyn Engine>,
    seed: Seed,
    turn: tokio::sync::Mutex<()>,
    actors: std::sync::Mutex<HashMap<String, Id>>,
}

/// The admission handle. Cheap to clone.
#[derive(Clone)]
pub struct Admission {
    inner: Arc<Inner>,
}

fn bad(msg: &str) -> Reply {
    refusal(400, "A0400", msg)
}

fn fault(msg: &str) -> Reply {
    refusal(500, "S0500", msg)
}

fn store_fault(e: &StoreError) -> Reply {
    match e {
        StoreError::NotLeader { .. } | StoreError::Busy => refusal(503, "S0503", &format!("the store cannot take a write now: {e:?}")),
        StoreError::Unknown | StoreError::TooLarge | StoreError::NotYet | StoreError::Stopped => fault(&format!("the store failed: {e:?}")),
    }
}

fn refused(rejections: &[eval::Rejection]) -> Reply {
    let list: Vec<Json> = rejections.iter().map(eval::Rejection::json).collect();
    let first = list.first().and_then(|r| r["message"].as_str()).unwrap_or("refused").to_owned();
    (409, json!({"error": first, "rejections": list}))
}

fn one_refusal(code: &'static str, object: &str, msg: String) -> Reply {
    refused(&[eval::Rejection { code, object: object.to_owned(), kind: String::new(), field: None, message: msg }])
}

/// A request's content: what was asked, so the same request ID with other content is told apart.
fn content(mode: Mode, input: &Input) -> Hash {
    let doc = json!({"op": mode.op(), "tenant": input.tenant, "changeset": input.changeset, "approval": input.approval});
    Hash(Sha256::digest(doc.to_string().as_bytes()).into())
}

fn field_values(def: &ng_kinds::KindDef, pairs: &[(&str, Value)]) -> Fields {
    let mut f = Fields::new();
    for (name, v) in pairs {
        if let Some(sf) = def.field(name) {
            f.insert(sf.id, encode(v));
        }
    }
    for sf in &def.fields {
        if let (false, Some(d)) = (f.contains_key(&sf.id), &sf.default) {
            f.insert(sf.id, encode(d));
        }
    }
    f
}

impl Admission {
    /// Opens admission on a store, writing the bootstrap entry when the store is empty: the
    /// root tenant, the kind that describes kinds, the seed's kinds, the release's actor and an
    /// actor for each person given.
    pub async fn open<S: Store>(store: Arc<S>, persons: &[String]) -> Result<Admission, String> {
        let seed = ng_kinds::seed()?;
        let a = Admission {
            inner: Arc::new(Inner {
                engine: Box::new(Boxed(store)),
                seed,
                turn: tokio::sync::Mutex::new(()),
                actors: std::sync::Mutex::new(HashMap::new()),
            }),
        };
        let empty = a.inner.engine.latest().await.map_err(|e| format!("the store: {e:?}"))?.point().index == Index(0);
        if empty {
            a.bootstrap(persons).await?;
        }
        for p in persons {
            a.ensure_actor(p).await.map_err(|(_, j)| format!("actor {p}: {j}"))?;
        }
        Ok(a)
    }

    async fn bootstrap(&self, persons: &[String]) -> Result<(), String> {
        let seed = &self.inner.seed;
        let mut ids = Fresh { ms: self.inner.engine.now().0 };
        let (root, kk, release) = (ids.fresh(), ids.fresh(), ids.fresh());
        let insert = |id: Id, tenant: Id, kind: Id, name: &str, set: Fields| RowOp {
            op: Op::Insert,
            id,
            tenant,
            kind,
            kind_rev: 1,
            class: Class::Declared,
            name: name.to_owned(),
            rev: 1,
            prev: 0,
            writer: release,
            target: None,
            set,
            old: Fields::new(),
        };
        let mut rows = vec![insert(kk, root, kk, ng_kinds::KIND_KIND, kind_kind().to_fields())];
        let mut kind_ids = HashMap::new();
        for k in &seed.kinds {
            let id = ids.fresh();
            kind_ids.insert(k.name.clone(), id);
            rows.push(insert(id, root, kk, &k.name, k.def.to_fields()));
        }
        let tenant = seed.kind("tenant").ok_or("the seed has no tenant kind")?;
        let actor = seed.kind("actor").ok_or("the seed has no actor kind")?;
        rows.push(insert(root, root, kind_ids["tenant"], "root", field_values(&tenant.def, &[])));
        let release_fields = field_values(&actor.def, &[("display", Value::Str("release".into())), ("type", Value::Str("release".into()))]);
        rows.push(insert(release, root, kind_ids["actor"], "release", release_fields));
        for p in persons {
            let f = field_values(&actor.def, &[("display", Value::Str(p.clone())), ("type", Value::Str("person".into()))]);
            rows.push(insert(ids.fresh(), root, kind_ids["actor"], p, f));
        }
        let p = Proposal {
            base: None,
            generation: Gen(1),
            tenant: root,
            actor: release,
            body: Body::Bootstrap { cluster_version: seed.cluster_version },
            request: None,
            rows,
            refs: Vec::new(),
            resolves: Vec::new(),
        };
        let c = self.inner.engine.commit(p).await.map_err(|e| format!("the bootstrap entry: {e:?}"))?;
        if c.verdict != Verdict::Applied || c.index != Index(1) {
            return Err(format!("the bootstrap entry was {:?} at index {}", c.verdict, c.index.0));
        }
        Ok(())
    }

    /// Makes the actor object of a person the credential file names, once: a token added while
    /// the server runs gets its actor at its first request.
    pub async fn ensure_actor(&self, person: &str) -> Result<(), Reply> {
        if self.inner.actors.lock().unwrap_or_else(std::sync::PoisonError::into_inner).contains_key(person) {
            return Ok(());
        }
        let _turn = self.inner.turn.lock().await;
        for _ in 0..TRIES {
            let r = self.inner.engine.latest().await.map_err(|e| store_fault(&e))?;
            let ms = self.inner.engine.now().0;
            let person_owned = person.to_owned();
            let step = tokio::task::spawn_blocking(move || -> Result<Result<Id, Proposal>, String> {
                let c = Catalog::open(&*r)?;
                let ak = c.kind_row(c.root, "actor")?.ok_or("there is no actor kind")?;
                if let Some(a) = c.find(c.root, ak.id, &person_owned)? {
                    return Ok(Ok(a.id));
                }
                let release = c.find(c.root, ak.id, "release")?.ok_or("there is no release actor")?;
                let def = c.def(&ak)?;
                let mut ids = Fresh { ms };
                let set = field_values(&def, &[("display", Value::Str(person_owned.clone())), ("type", Value::Str("person".into()))]);
                let point = c.r.point();
                Ok(Err(Proposal {
                    base: Some(point.change),
                    generation: Gen(1),
                    tenant: c.root,
                    actor: release.id,
                    body: Body::Decision { id: ids.fresh(), target: None, reason: "enrol".into(), read_at: point.index },
                    request: None,
                    rows: vec![RowOp {
                        op: Op::Insert,
                        id: ids.fresh(),
                        tenant: c.root,
                        kind: ak.id,
                        kind_rev: ak.rev,
                        class: def.class,
                        name: person_owned,
                        rev: 1,
                        prev: 0,
                        writer: release.id,
                        target: None,
                        set,
                        old: Fields::new(),
                    }],
                    refs: Vec::new(),
                    resolves: Vec::new(),
                }))
            })
            .await
            .map_err(|e| fault(&format!("enrolment panicked: {e}")))?
            .map_err(|e| fault(&e))?;
            match step {
                Ok(id) => {
                    self.inner.actors.lock().unwrap_or_else(std::sync::PoisonError::into_inner).insert(person.to_owned(), id);
                    return Ok(());
                }
                Err(p) => {
                    let c = self.inner.engine.commit(p).await.map_err(|e| store_fault(&e))?;
                    match c.verdict {
                        Verdict::Applied | Verdict::FailedStale | Verdict::FailedName => continue,
                        Verdict::Replayed | Verdict::FailedRequest | Verdict::FailedPrev | Verdict::FailedIdentity | Verdict::FailedHeld => {
                            return Err(fault(&format!("enrolling {person}: {:?}", c.verdict)));
                        }
                    }
                }
            }
        }
        Err(fault("enrolment did not settle"))
    }

    pub async fn apply(&self, who: &Caller, body: &[u8]) -> Reply {
        self.turn(Mode::Apply, who, body).await
    }

    pub async fn plan(&self, who: &Caller, body: &[u8]) -> Reply {
        self.turn(Mode::Plan, who, body).await
    }

    pub async fn approve(&self, who: &Caller, body: &[u8]) -> Reply {
        self.turn(Mode::Approve, who, body).await
    }

    async fn turn(&self, mode: Mode, who: &Caller, body: &[u8]) -> Reply {
        let input: Input = match serde_json::from_slice(body) {
            Ok(i) => i,
            Err(e) => return bad(&format!("the request body: {e}")),
        };
        if !who.may_write(&input.tenant) {
            return hidden();
        }
        if let Err(r) = self.ensure_actor(&who.person).await {
            return r;
        }
        let _turn = self.inner.turn.lock().await;
        for _ in 0..TRIES {
            let r = match self.inner.engine.latest().await {
                Ok(r) => r,
                Err(e) => return store_fault(&e),
            };
            let inner = self.inner.clone();
            let input = input.clone();
            let person = who.person.clone();
            let ms = self.inner.engine.now().0;
            let step = tokio::task::spawn_blocking(move || evaluate_turn(mode, &input, &person, &*r, &inner.seed, ms)).await;
            let step = match step {
                Ok(Ok(s)) => s,
                Ok(Err(e)) => return fault(&e),
                Err(e) => return fault(&format!("the evaluation panicked: {e}")),
            };
            let (proposal, mut reply) = match step {
                Step::Answer(r) => return r,
                Step::Commit { proposal, reply } => (proposal, reply),
            };
            let committed = match self.inner.engine.commit(*proposal).await {
                Ok(c) => c,
                Err(e) => return store_fault(&e),
            };
            match committed.verdict {
                Verdict::Applied => {
                    if let Json::Object(m) = &mut reply {
                        m.insert("index".into(), json!(ix(committed.index)));
                    }
                    return (200, reply);
                }
                // The store moved, or a request landed between the read and the commit: evaluate again.
                Verdict::FailedStale | Verdict::Replayed => continue,
                Verdict::FailedRequest => return one_refusal("P0701", "", "the request ID was used for another request".into()),
                Verdict::FailedPrev | Verdict::FailedIdentity | Verdict::FailedName | Verdict::FailedHeld => {
                    return fault(&format!("the store failed the entry at index {}: {:?}", committed.index.0, committed.verdict));
                }
            }
        }
        refusal(503, "S0503", "the store kept moving under the evaluation")
    }
}

fn hidden_err<T>(r: Result<Option<T>, String>) -> Result<Result<T, Reply>, String> {
    r.map(|o| o.ok_or_else(hidden))
}

/// One turn's evaluation at one read point. Blocking: it reads the store.
fn evaluate_turn(mode: Mode, input: &Input, person: &str, r: &dyn Reader, seed: &Seed, ms: i64) -> Result<Step, String> {
    let c = Catalog::open(r)?;
    let point = r.point();
    let tenant = match hidden_err(c.tenant_id(&input.tenant))? {
        Ok(t) => t,
        Err(reply) => return Ok(Step::Answer(reply)),
    };
    let ak = c.kind_row(c.root, "actor")?.ok_or("there is no actor kind")?;
    let actor = c.find(c.root, ak.id, person)?.ok_or_else(|| format!("{person} has no actor"))?.id;

    // A request ID seen before: the same request is answered as it was, another refused.
    let mut request = None;
    if mode != Mode::Plan
        && let Some(rid) = &input.request_id
    {
        let Some(id) = parse_id(rid) else { return Ok(Step::Answer(bad(&format!("request_id {rid:?} is not an identity")))) };
        let want = content(mode, input);
        if let Some(row) = r.request(actor, id).map_err(|e| format!("the store's read failed: {e:?}"))? {
            if row.content != want {
                return Ok(Step::Answer(one_refusal("P0701", "", format!("the request ID {rid} was used for another request"))));
            }
            let mut reply: Json = serde_json::from_slice(&row.reply).map_err(|e| format!("a stored reply: {e}"))?;
            if let Json::Object(m) = &mut reply {
                m.insert("index".into(), json!(ix(row.index)));
                m.insert("replayed".into(), json!(true));
            }
            return Ok(Step::Answer((200, reply)));
        }
        request = Some((id, want));
    }

    // An approval stands for its changeset: evaluated again now, it must make the same diff.
    let mut approved = None;
    let cs_json = match (&input.approval, &input.changeset, mode) {
        (Some(a), None, Mode::Apply) => {
            let ap = parse_id(a).map(|id| c.get(id)).transpose()?.flatten();
            let apk = c.kind_row(c.root, "approval")?.ok_or("there is no approval kind")?;
            let ap = ap.filter(|row| row.kind == apk.id && row.tenant == tenant && row.state == ng_model::State::Live);
            let Some(ap) = ap else {
                return Ok(Step::Answer(one_refusal("P0703", "", format!("there is no approval {a} in this tenant"))));
            };
            let def = c.def(&apk)?;
            let text = |name: &str| -> Option<String> {
                let f = def.field(name)?;
                match ng_kinds::decode(ap.fields.get(&f.id)?).ok()? {
                    Value::Str(s) => Some(s),
                    Value::Absent | Value::Int(_) | Value::Bool(_) | Value::List(_) | Value::Map(_) | Value::Record(_) => None,
                }
            };
            let (Some(input_text), Some(diff)) = (text("input"), text("diff")) else { return Err("an approval without its input".into()) };
            approved = Some(diff);
            serde_json::from_str::<Json>(&input_text).map_err(|e| format!("an approval's input: {e}"))?
        }
        (None, Some(cs), Mode::Apply | Mode::Plan | Mode::Approve) => cs.clone(),
        (Some(_), Some(_), Mode::Apply | Mode::Plan | Mode::Approve) | (Some(_), None, Mode::Plan | Mode::Approve) | (None, None, Mode::Apply | Mode::Plan | Mode::Approve) => {
            return Ok(Step::Answer(bad("a request carries a changeset, or (to apply) an approval")));
        }
    };
    let cs: Changeset = match serde_json::from_value(cs_json.clone()) {
        Ok(cs) => cs,
        Err(e) => return Ok(Step::Answer(bad(&format!("the changeset: {e}")))),
    };
    let mut ids = Fresh { ms };
    let ev: Evaluation = eval::evaluate(&c, seed, tenant, actor, &cs, &mut ids)?;
    let diff_hash = canon::hash_text(&ev.diff);
    if mode == Mode::Plan {
        let rejections: Vec<Json> = ev.rejections.iter().map(eval::Rejection::json).collect();
        return Ok(Step::Answer((
            200,
            json!({"read_at": ix(point.index), "objects": ev.plan_objects, "references": ev.references, "rejections": rejections, "diff_hash": diff_hash}),
        )));
    }
    if !ev.rejections.is_empty() {
        return Ok(Step::Answer(refused(&ev.rejections)));
    }
    if let Some(want) = approved
        && want != diff_hash
    {
        return Ok(Step::Answer(one_refusal("P0702", "", "the changeset no longer makes the diff that was approved".into())));
    }
    let with_request = |reply: &Json| {
        request.map(|(id, content)| Request { actor, id, content, reply: reply.to_string().into_bytes() })
    };
    match mode {
        Mode::Approve => {
            let apk = c.kind_row(c.root, "approval")?.ok_or("there is no approval kind")?;
            let def = c.def(&apk)?;
            let id = ids.fresh();
            let set = field_values(
                &def,
                &[
                    ("input", Value::Str(cs_json.to_string())),
                    ("diff", Value::Str(diff_hash.clone())),
                    ("proposer", Value::Str(id_text(actor))),
                ],
            );
            let reply = json!({"approval": id_text(id), "diff_hash": diff_hash});
            let row = RowOp {
                op: Op::Insert,
                id,
                tenant,
                kind: apk.id,
                kind_rev: apk.rev,
                class: def.class,
                name: id_text(id),
                rev: 1,
                prev: 0,
                writer: actor,
                target: None,
                set,
                old: Fields::new(),
            };
            let proposal = Proposal {
                base: Some(point.change),
                generation: Gen(1),
                tenant,
                actor,
                body: Body::Decision { id, target: None, reason: "approval".into(), read_at: point.index },
                request: with_request(&reply),
                rows: vec![row],
                refs: Vec::new(),
                resolves: Vec::new(),
            };
            Ok(Step::Commit { proposal: Box::new(proposal), reply })
        }
        Mode::Apply => {
            if ev.unchanged() {
                return Ok(Step::Answer((200, json!({"index": ix(point.index), "objects": [], "outcomes": 0, "unchanged": true}))));
            }
            let cs_id = ids.fresh();
            let mut m = Map::new();
            m.insert("changeset".into(), json!(id_text(cs_id)));
            m.insert("objects".into(), Json::Array(ev.reply_objects.clone()));
            m.insert("outcomes".into(), json!(ev.rows.len()));
            let reply = Json::Object(m);
            let proposal = Proposal {
                base: Some(point.change),
                generation: Gen(1),
                tenant,
                actor,
                body: Body::Changeset { id: cs_id, agent: None, diff: ev.diff, changes: ev.changes },
                request: with_request(&reply),
                rows: ev.rows,
                refs: ev.refs,
                resolves: ev.resolves,
            };
            Ok(Step::Commit { proposal: Box::new(proposal), reply })
        }
        Mode::Plan => Err("a plan is not committed".into()),
    }
}
