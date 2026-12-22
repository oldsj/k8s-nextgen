//! The admission turn: a changeset evaluated into a proposal at one read point and committed;
//! a plan as the same with no commit; an approval as an evaluation kept for later; request IDs;
//! the bootstrap entry; enrolment; `secret set` in its smallest form.
//!
//! A write takes the request's bearer token, never an actor: the token is checked against the
//! server's credentials, the one `Auth` admission enrols and makes its reads with
//! (`Admission::reads`). It is authorised inside its turn, at the turn's read point: the token is
//! checked again against the credential file, then `Sight::may_write` tests the tenant path
//! against the token's line and the actor's grants (A0101, 403, the same for a tenant that does
//! not exist), then the changeset's own rules (P0402, P0401, P0704), quotas and budgets.
//!
//! One turn runs at a time. A turn reads the store at its latest point, evaluates off the async
//! threads, and commits with that point's `change` as its base, so a proposal evaluated against
//! a store that moved is refused by the applier (`FailedStale`) and evaluated again. Admission
//! reaches the store only through the trait, boxed by `Admission::open`, the one public item
//! with a store type parameter; no public item returns a reader.
#![forbid(unsafe_code)]

mod canon;
mod enrol;
mod eval;
mod files;
mod ledger;
mod quota;

use eval::{Changeset, Evaluation, Ids, Who};
use ledger::{Ledger, Seen, always_admitted, budget_field};
use ng_authz::{Actor, Auth, Catalog, Reads, Reply, Sight, hidden, id_text, ix, parse_id, refusal};
use ng_kinds::{Seed, Value, encode, kind_kind};
use ng_model::{Body, Budget, Caller as ReadCaller, Class, Committed, Fields, Gen, Hash, Id, Index, Op, Proposal, Request, RowOp, State, Verdict};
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
    /// To approve: the person who alone may apply the approval.
    #[serde(default, rename = "for")]
    for_person: Option<String>,
}

/// `secret set` in its smallest form: the secret's name and the names of the fields it holds.
/// No value is made or kept in this slice.
#[derive(Clone, Debug)]
struct SecretSet {
    name: String,
    keys: Vec<String>,
}

/// When enrolment last ran: the credential file's generation, and, while a line waits for its
/// tenant, the index it was tried at.
#[derive(Default)]
struct Enrolled {
    generation: u64,
    waiting: Option<Index>,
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
    auth: Arc<Auth>,
    reads: Reads,
    turn: tokio::sync::Mutex<()>,
    ledger: std::sync::Mutex<Ledger>,
    enrolled: std::sync::Mutex<Enrolled>,
    requests: Requests,
}

/// Where a turn finds a request ID it has seen: the store's record of the entry that carried it,
/// so the answer outlives the process. In C3's one break (`break-requests`) it is a map in memory
/// in place of the entry, which a kill empties: the request cases then fail across a kill.
#[derive(Default)]
struct Requests {
    #[cfg(feature = "break-requests")]
    seen: std::sync::Mutex<HashMap<(Id, Id), ng_model::RequestRow>>,
}

impl Requests {
    #[cfg(not(feature = "break-requests"))]
    fn find(&self, r: &dyn Reader, actor: Id, id: Id) -> Result<Option<ng_model::RequestRow>, String> {
        r.request(actor, id).map_err(|e| format!("the store's read failed: {e:?}"))
    }

    #[cfg(feature = "break-requests")]
    fn find(&self, _r: &dyn Reader, actor: Id, id: Id) -> Result<Option<ng_model::RequestRow>, String> {
        Ok(self.seen.lock().unwrap_or_else(std::sync::PoisonError::into_inner).get(&(actor, id)).cloned())
    }

    #[cfg(feature = "break-requests")]
    fn applied(&self, req: Option<Request>, index: Index) {
        if let Some(q) = req {
            let row = ng_model::RequestRow { content: q.content, index, reply: q.reply };
            self.seen.lock().unwrap_or_else(std::sync::PoisonError::into_inner).insert((q.actor, q.id), row);
        }
    }
}

/// The admission handle. Cheap to clone.
#[derive(Clone)]
pub struct Admission {
    inner: Arc<Inner>,
}

fn unknown_token() -> Reply {
    refusal(401, "A0100", "the token is unknown or has expired")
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
        StoreError::Unknown | StoreError::TooLarge | StoreError::NotYet | StoreError::Stopped | StoreError::Engine(_) => fault(&format!("the store failed: {e:?}")),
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
    let doc = json!({"op": mode.op(), "tenant": input.tenant, "changeset": input.changeset, "approval": input.approval, "for": input.for_person});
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
    /// Opens admission on a store, writing the bootstrap entry when the store is empty (the
    /// root tenant, the kind that describes kinds, the seed's kinds and the release's actor),
    /// then enrols the credential file's lines. `auth` is the server's credentials, the one
    /// `Auth` both admission and the reads (`Admission::reads`) check tokens against.
    pub async fn open<S: Store>(store: Arc<S>, auth: Arc<Auth>) -> Result<Admission, String> {
        let seed = ng_kinds::seed()?;
        let reads = Reads::new(Arc::clone(&store), Arc::clone(&auth));
        let a = Admission {
            inner: Arc::new(Inner {
                engine: Box::new(Boxed(store)),
                seed,
                auth,
                reads,
                turn: tokio::sync::Mutex::new(()),
                ledger: std::sync::Mutex::new(Ledger::default()),
                enrolled: std::sync::Mutex::new(Enrolled::default()),
                requests: Requests::default(),
            }),
        };
        // Empty: no entry carries a proposal. A store on disk writes entries of its own (its
        // membership, and a blank entry each time a leader starts) at indexes that hold no entry
        // a reader sees, so the store's index is not the test.
        let r = a.inner.engine.latest().await.map_err(|e| format!("the store: {e:?}"))?;
        let empty = tokio::task::block_in_place(|| r.index_at(i64::MAX)).map_err(|e| format!("the store: {e:?}"))?.is_none();
        drop(r);
        if empty {
            a.bootstrap().await?;
        }
        a.enrol_now().await.map_err(|(_, j)| format!("enrolment: {j}"))?;
        Ok(a)
    }

    async fn bootstrap(&self) -> Result<(), String> {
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
        // The first entry with a proposal; on disk its index is past the store's own entries.
        if c.verdict != Verdict::Applied {
            return Err(format!("the bootstrap entry was {:?} at index {}", c.verdict, c.index.0));
        }
        Ok(())
    }

    /// The reads, on the same store and the same credentials as admission.
    pub fn reads(&self) -> Reads {
        self.inner.reads.clone()
    }

    /// A request's token, before its read or turn: refused when the server's credentials do
    /// not hold it, and then the file's lines enrolled if they changed.
    pub async fn admit(&self, token: &str) -> Result<(), Reply> {
        if self.inner.auth.check(token).is_none() {
            return Err(unknown_token());
        }
        self.enrol().await
    }

    /// Enrols the credential file's lines when the file changed since the last enrolment, or
    /// when a line waited for its tenant and the store has moved since. Cheap when neither: the
    /// API calls it at every request, before the request's own read or turn.
    pub async fn enrol(&self) -> Result<(), Reply> {
        let (generation, _) = self.inner.auth.lines();
        let waiting = {
            let st = self.inner.enrolled.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            if st.generation == generation && st.waiting.is_none() {
                return Ok(());
            }
            if st.generation == generation { st.waiting } else { None }
        };
        if let Some(at) = waiting {
            let now = self.inner.engine.latest().await.map_err(|e| store_fault(&e))?.point().index;
            if now == at {
                return Ok(());
            }
        }
        self.enrol_now().await
    }

    async fn enrol_now(&self) -> Result<(), Reply> {
        let _turn = self.inner.turn.lock().await;
        let (generation, lines) = self.inner.auth.lines();
        for _ in 0..2 * TRIES {
            let r = self.inner.engine.latest().await.map_err(|e| store_fault(&e))?;
            let ms = self.inner.engine.now().0;
            let at = r.point().index;
            let next = tokio::task::block_in_place(|| {
                let c = Catalog::open(&*r)?;
                enrol::next(&c, &lines, ms)
            })
            .map_err(|e| fault(&e))?;
            // Let go of the read point before the commit, as a turn does.
            drop(r);
            let Some(p) = next.proposal else {
                // Said once a pass settles, so each enrolment says it once.
                for n in &next.notes {
                    eprintln!("{n}");
                }
                let mut st = self.inner.enrolled.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                st.generation = generation;
                st.waiting = next.waiting.then_some(at);
                return Ok(());
            };
            let c = self.inner.engine.commit(p).await.map_err(|e| store_fault(&e))?;
            match c.verdict {
                Verdict::Applied | Verdict::FailedStale | Verdict::FailedName => continue,
                Verdict::Replayed | Verdict::FailedRequest | Verdict::FailedPrev | Verdict::FailedIdentity | Verdict::FailedHeld => {
                    return Err(fault(&format!("enrolment: {:?}", c.verdict)));
                }
            }
        }
        Err(fault("enrolment did not settle"))
    }

    /// Each write takes the request's bearer token, checked against the server's credentials,
    /// never an actor the caller made.
    pub async fn apply(&self, token: &str, body: &[u8]) -> Reply {
        let Some(who) = self.inner.auth.check(token) else { return unknown_token() };
        self.turn(Mode::Apply, &who, body, None).await
    }

    pub async fn plan(&self, token: &str, body: &[u8]) -> Reply {
        let Some(who) = self.inner.auth.check(token) else { return unknown_token() };
        self.turn(Mode::Plan, &who, body, None).await
    }

    pub async fn approve(&self, token: &str, body: &[u8]) -> Reply {
        let Some(who) = self.inner.auth.check(token) else { return unknown_token() };
        self.turn(Mode::Approve, &who, body, None).await
    }

    /// `secret set` in its smallest form: `{"op": "set", "set": {"generate": [names]}}` writes
    /// the secret object `name` in `tenant` with those field names and its next version. The
    /// values are neither made nor kept in this slice.
    pub async fn secret_apply(&self, token: &str, tenant: &str, name: &str, body: &[u8]) -> Reply {
        let Some(who) = self.inner.auth.check(token) else { return unknown_token() };
        let doc: Json = match serde_json::from_slice(body) {
            Ok(d) => d,
            Err(e) => return bad(&format!("the request body: {e}")),
        };
        if doc["op"] != "set" {
            return refusal(501, "A0501", "only the op set is built in this release");
        }
        let mut keys: Vec<String> = doc["set"]["generate"].as_array().map(|a| a.iter().filter_map(|k| k.as_str().map(str::to_owned)).collect()).unwrap_or_default();
        keys.sort();
        keys.dedup();
        let input = serde_json::to_vec(&json!({"tenant": tenant})).unwrap_or_default();
        self.turn(Mode::Apply, &who, &input, Some(SecretSet { name: name.to_owned(), keys })).await
    }

    async fn turn(&self, mode: Mode, who: &Actor, body: &[u8], secret: Option<SecretSet>) -> Reply {
        let input: Input = match serde_json::from_slice(body) {
            Ok(i) => i,
            Err(e) => return bad(&format!("the request body: {e}")),
        };
        let _turn = self.inner.turn.lock().await;
        // The token again, inside the turn: one removed while its request waited writes nothing.
        if !self.inner.auth.still(who) {
            return unknown_token();
        }
        for _ in 0..TRIES {
            let r = match self.inner.engine.latest().await {
                Ok(r) => r,
                Err(e) => return store_fault(&e),
            };
            let (ms, run) = self.inner.engine.now();
            let step = tokio::task::block_in_place(|| {
                let at = Turn { mode, input: &input, secret: secret.as_ref(), actor: who, seed: &self.inner.seed, ms, run, requests: &self.inner.requests };
                evaluate_turn(&at, &*r, &self.inner.ledger)
            });
            // The read point is let go before the commit, which the store tests by `base`. A
            // reader held across the commit keeps SQLite's write-ahead log from restarting, and
            // past 16 MiB of log the applier then checkpoints after every commit.
            drop(r);
            let step = match step {
                Ok(s) => s,
                Err(e) => return fault(&e),
            };
            let (proposal, mut reply) = match step {
                Step::Answer(r) => return r,
                Step::Commit { proposal, reply } => (proposal, reply),
            };
            #[cfg(feature = "break-requests")]
            let req = proposal.request.clone();
            let committed = match self.inner.engine.commit(*proposal).await {
                Ok(c) => c,
                Err(e) => return store_fault(&e),
            };
            match committed.verdict {
                Verdict::Applied => {
                    #[cfg(feature = "break-requests")]
                    self.inner.requests.applied(req, committed.index);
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

/// What one turn evaluates.
struct Turn<'t> {
    mode: Mode,
    input: &'t Input,
    secret: Option<&'t SecretSet>,
    actor: &'t Actor,
    seed: &'t Seed,
    ms: i64,
    run: i64,
    requests: &'t Requests,
}

fn hidden_err<T>(r: Result<Option<T>, String>) -> Result<Result<T, Reply>, String> {
    r.map(|o| o.ok_or_else(hidden))
}

fn text_of(def: &ng_kinds::KindDef, row: &ng_model::Row, name: &str) -> Option<String> {
    let f = def.field(name)?;
    match ng_kinds::decode(row.fields.get(&f.id)?).ok()? {
        Value::Str(s) => Some(s),
        Value::Absent | Value::Int(_) | Value::Bool(_) | Value::List(_) | Value::Map(_) | Value::Record(_) => None,
    }
}

/// The changeset `secret set` stands for: the secret object with its field names and its next
/// version.
fn secret_changeset(c: &Catalog<'_>, tenant: Id, s: &SecretSet) -> Result<Json, String> {
    let sk = c.kind_row(c.root, "secret")?.ok_or("there is no secret kind")?;
    let def = c.def(&sk)?;
    let version = match c.find(tenant, sk.id, &s.name)? {
        Some(row) => Catalog::values(&def, &row)
            .into_iter()
            .find(|(_, n, _)| n == "version")
            .map_or(0, |(_, _, v)| match v {
                Value::Int(n) => n,
                Value::Absent | Value::Str(_) | Value::Bool(_) | Value::List(_) | Value::Map(_) | Value::Record(_) => 0,
            }),
        None => 0,
    };
    Ok(json!({"changes": [{"op": "put", "kind": "secret", "name": s.name, "fields": {"version": version + 1, "keys": s.keys}}]}))
}

/// One turn's evaluation at one read point. Blocking: it reads the store.
fn evaluate_turn(t: &Turn<'_>, r: &dyn Reader, ledger: &std::sync::Mutex<Ledger>) -> Result<Step, String> {
    let (mode, input, seed) = (t.mode, t.input, t.seed);
    let c = Catalog::open(r)?;
    let point = r.point();
    let ak = c.kind_row(c.root, "actor")?.ok_or("there is no actor kind")?;
    let release = c.find(c.root, ak.id, "release")?.ok_or("there is no release actor")?.id;
    let mut ledger = ledger.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    ledger.fold(&c, release)?;

    // The write test first, before the tenant is looked up: a tenant outside the token's line
    // is refused the same whether it exists or not.
    let sight = Sight::of(&c, t.actor)?;
    if let Err(reply) = sight.may_write(&input.tenant) {
        return Ok(Step::Answer(reply));
    }
    let tenant = match hidden_err(c.tenant_id(&input.tenant))? {
        Ok(t) => t,
        Err(reply) => return Ok(Step::Answer(reply)),
    };
    // The actor the token holds by (its agent's, for an agent's token), and the person it
    // writes as: the writer of the rows and of the entry, an agent's token too (ADR 0004).
    let actor = t.actor.id();
    let writer = t.actor.writer();
    for a in [actor, writer] {
        if c.get(a)?.is_none_or(|a| a.state != State::Live || a.kind != ak.id) {
            return Ok(Step::Answer(refusal(401, "A0100", "the token's person is not enrolled")));
        }
    }
    let agent = t.actor.agent().map(|_| actor);

    // A request ID seen before: the same request is answered as it was, another refused.
    let mut request = None;
    if mode != Mode::Plan
        && let Some(rid) = &input.request_id
    {
        let Some(id) = parse_id(rid) else { return Ok(Step::Answer(bad(&format!("request_id {rid:?} is not an identity")))) };
        let want = content(mode, input);
        if let Some(row) = t.requests.find(r, actor, id)? {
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

    // An approval stands for its changeset: evaluated again now, it must make the same diff,
    // and one made for a named person is applied by that person only.
    let mut approved = None;
    let cs_json = match (&input.approval, &input.changeset, mode, t.secret) {
        (_, _, _, Some(s)) => secret_changeset(&c, tenant, s)?,
        (Some(a), None, Mode::Apply, None) => {
            let ap = parse_id(a).map(|id| c.get(id)).transpose()?.flatten();
            let apk = c.kind_row(c.root, "approval")?.ok_or("there is no approval kind")?;
            let ap = ap.filter(|row| row.kind == apk.id && row.tenant == tenant && row.state == State::Live);
            let Some(ap) = ap else {
                return Ok(Step::Answer(one_refusal("P0703", "", format!("there is no approval {a} in this tenant"))));
            };
            let def = c.def(&apk)?;
            let (Some(input_text), Some(diff)) = (text_of(&def, &ap, "input"), text_of(&def, &ap, "diff")) else {
                return Err("an approval without its input".into());
            };
            if let Some(named) = text_of(&def, &ap, "for").filter(|f| !f.is_empty())
                && named != t.actor.person()
            {
                return Ok(Step::Answer(one_refusal("P0704", &id_text(ap.id), format!("the approval is for {named}, who alone may apply it"))));
            }
            approved = Some(diff);
            serde_json::from_str::<Json>(&input_text).map_err(|e| format!("an approval's input: {e}"))?
        }
        (None, Some(cs), Mode::Apply | Mode::Plan | Mode::Approve, None) => cs.clone(),
        (Some(_), Some(_), Mode::Apply | Mode::Plan | Mode::Approve, None)
        | (Some(_), None, Mode::Plan | Mode::Approve, None)
        | (None, None, Mode::Apply | Mode::Plan | Mode::Approve, None) => {
            return Ok(Step::Answer(bad("a request carries a changeset, or (to apply) an approval")));
        }
    };
    let cs: Changeset = match serde_json::from_value(cs_json.clone()) {
        Ok(cs) => cs,
        Err(e) => return Ok(Step::Answer(bad(&format!("the changeset: {e}")))),
    };
    let mut ids = Fresh { ms: t.ms };
    let who = Who { actor: writer, sight: &sight, release, secret_set: t.secret.is_some() };
    let ev: Evaluation = eval::evaluate(&c, seed, tenant, &who, &ledger, &cs, &mut ids)?;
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
    if mode == Mode::Apply && ev.unchanged() {
        return Ok(Step::Answer((200, json!({"index": ix(point.index), "objects": [], "outcomes": 0, "unchanged": true}))));
    }

    // The write budget, at the turn's running time: a refusable write is refused while the
    // changes level is spent, one never refused for that while the allowance is.
    if actor != release
        && let Some(h) = ledger.nearest(&c, tenant)?
        && let Some(b) = ledger.get(h)
    {
        let wb = budget_field(&c)?;
        let keys: Vec<Vec<ng_model::FieldId>> = ev.rows.iter().map(|r| r.set.keys().copied().collect()).collect();
        let seen: Vec<Seen<'_>> = ev.rows.iter().zip(&keys).map(|(r, k)| Seen { op: r.op, id: r.id, kind: r.kind, fields: k }).collect();
        let always = mode == Mode::Apply && ev.refs.is_empty() && ev.resolves.is_empty() && always_admitted(tenant, c.tenant_kind, wb, &seen);
        // The tenant whose budget is spent is named only to an actor that may read it.
        if always && b.allowance.at(t.run) <= 0 {
            let msg = sight.tell(
                &c,
                h,
                |path| format!("the write budget of tenant {path} has spent its allowance; try again later"),
                "the write budget of a tenant above this one has spent its allowance; try again later",
            )?;
            return Ok(Step::Answer(refusal(429, "Q0104", &msg)));
        }
        if !always && b.changes.at(t.run) <= 0 {
            let msg = sight.tell(&c, h, |path| format!("the write budget of tenant {path} is spent; try again later"), "the write budget of a tenant above this one is spent; try again later")?;
            return Ok(Step::Answer(refusal(429, "Q0102", &msg)));
        }
    }
    drop(ledger);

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
                    ("proposer", Value::Str(id_text(writer))),
                    ("for", Value::Str(input.for_person.clone().unwrap_or_default())),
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
                writer,
                target: None,
                set,
                old: Fields::new(),
            };
            let proposal = Proposal {
                base: Some(point.change),
                generation: Gen(1),
                tenant,
                actor: writer,
                body: Body::Decision { id, target: None, reason: "approval".into(), read_at: point.index },
                request: with_request(&reply),
                rows: vec![row],
                refs: Vec::new(),
                resolves: Vec::new(),
            };
            Ok(Step::Commit { proposal: Box::new(proposal), reply })
        }
        Mode::Apply => {
            let cs_id = ids.fresh();
            let mut m = Map::new();
            m.insert("changeset".into(), json!(id_text(cs_id)));
            m.insert("objects".into(), Json::Array(ev.reply_objects.clone()));
            m.insert("outcomes".into(), json!(ev.rows.len() - ev.rewritten));
            if ev.rewritten > 0 {
                m.insert("rewritten".into(), json!(ev.rewritten));
            }
            let reply = Json::Object(m);
            let proposal = Proposal {
                base: Some(point.change),
                generation: Gen(1),
                tenant,
                actor: writer,
                body: Body::Changeset { id: cs_id, agent, diff: ev.diff, changes: ev.changes },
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
