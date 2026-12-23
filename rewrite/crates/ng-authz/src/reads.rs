//! Every read the API makes. A route gives the request's bearer token and names the read
//! (`Reads::read`); the token is checked against the server's own credentials, the `Auth` the
//! reads were made with, and a `ReadProof` is made for the actor it is, after testing the
//! actor's reach. The proof never leaves this crate: no route is given one, so none can keep
//! one past its request, and none can be made from an actor a caller built. The target (a
//! tenant, or an object named by identity) is resolved at the read's point and the reach at the
//! latest point, so an as-of read is authorized by today's grants. A target that does not exist
//! and one the actor may not read both end in `hidden`.
//!
//! Reads run on the async thread inside `block_in_place`, so they may borrow the proof; the
//! server runs on tokio's multi-thread runtime, which that needs.
//!
//! A read waits for its turn in a fair queue first (`Reads::turn`, ADR 0022), holding no thread
//! and no connection, and holds one connection at a time in it, from before its proof to its end.

use crate::catalog::{Catalog, ended, ix, parse_index};
use crate::erase::{Opener, boxed};
use crate::creds::Auth;
use crate::fair::{Place, Queue, Turn};
use crate::proof::{Actor, ReadProof, Reach, Sight, Target, covers, is_secret_kind, reach, text_field};
use crate::{Reply, fault, hidden, id_text, parse_id, refusal};
use ng_kinds::{KindDef, Value, decode, display};
use ng_model::{Body, Changes, Id, Index, Page, Paged, Row, State, Verdict};
use ng_storeapi::{ReadError, Reader, Store, StoreError};
use serde_json::{Map, Value as Json, json};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::{Arc, PoisonError};
use std::time::Duration;

type Query = HashMap<String, String>;

/// Why a read gives no answer: hidden (missing, or not the actor's to read), a bad request, a
/// reader the store ended, or a fault of the store.
enum Fail {
    Hidden,
    Bad(String),
    Ended,
    Fault(String),
}

impl From<String> for Fail {
    fn from(s: String) -> Fail {
        if ended(&s) { Fail::Ended } else { Fail::Fault(s) }
    }
}

/// The answer to a fault in its own words, which are for whoever reads the root alone.
pub fn faulted(said: &str) -> Reply {
    match Fail::from(said.to_owned()) {
        Fail::Fault(m) => refusal(500, "S0500", &m),
        f @ (Fail::Hidden | Fail::Bad(_) | Fail::Ended) => fail_reply(f),
    }
}

fn fail_reply(f: Fail) -> Reply {
    match f {
        Fail::Hidden => hidden(),
        Fail::Bad(m) => refusal(400, "A0400", &m),
        Fail::Ended => refusal(503, "S0503", "the store ended this read, because its 5 s were over or to cut its own log: try it again, or ask for less"),
        Fail::Fault(m) => fault(&m),
    }
}

fn reply(r: Result<Json, Fail>) -> Reply {
    match r {
        Ok(j) => (200, j),
        Err(f) => fail_reply(f),
    }
}

fn rd<T>(r: Result<T, ReadError>) -> Result<T, Fail> {
    r.map_err(|e| Fail::from(format!("the store's read failed: {e:?}")))
}

/// Every item of a paged read.
fn all<T>(mut page: impl FnMut(Page) -> Result<Paged<T>, ReadError>) -> Result<Vec<T>, Fail> {
    let mut out = Vec::new();
    let mut after = None;
    loop {
        let p = rd(page(Page { after: after.take(), limit: 0 }))?;
        out.extend(p.items);
        match p.next {
            Some(n) => after = Some(n),
            None => return Ok(out),
        }
    }
}

fn need<'q>(q: &'q Query, k: &str) -> Result<&'q str, Fail> {
    q.get(k).map(String::as_str).ok_or_else(|| Fail::Bad(format!("the query needs {k}")))
}

/// A referrer's key as a reply gives it, "IDENTITY/FIELD/POS", in the order pages follow.
fn ref_key(s: &str) -> Option<([u8; 16], u32, u32)> {
    let mut it = s.split('/');
    let (id, field, pos) = (parse_id(it.next()?)?, it.next()?.parse().ok()?, it.next()?.parse().ok()?);
    it.next().is_none().then_some((id.0, field, pos))
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

/// Whether an entry is a person's write: a changeset or an approval, which is a decision no
/// controller's declaration stands behind.
fn written(body: &Body) -> bool {
    match body {
        Body::Changeset { .. } => true,
        Body::Decision { reason, declared, .. } => reason == "approval" && *declared == 0,
        Body::Bootstrap { .. } | Body::Finalize { .. } => false,
    }
}

/// How many reads run at once: the four connections `ng-member` opens for tenants
/// (`Readers::open`), of which a turn holds one at a time, so none waits for one with a thread.
const TURNS: usize = 4;
/// How many of them one child of the root has, with everything below it.
const EACH: usize = 2;
/// How many reads of one actor wait. One more is refused at once.
const WAITING: usize = 16;
/// How long a read waits for its turn.
const PATIENCE: Duration = Duration::from_secs(5);

/// The reads, with the store boxed behind them and the server's credentials beside it.
#[derive(Clone)]
pub struct Reads {
    store: Arc<dyn Opener>,
    auth: Arc<Auth>,
    turns: Queue,
    /// Admission's queue, for its figures alone.
    writes: Queue,
}

/// The reads a route may name.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Read {
    Object,
    Objects,
    History,
    Referrers,
    Kinds,
    Changesets,
    Decisions,
    Diff,
    Usage,
    Files,
    Secrets,
}

/// What a person asks the controllers about, as a route names it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Of {
    /// The object with an `id`, or with a `kind` and a `name` in a `tenant`.
    Object,
    /// As that, of the kind `workload`.
    Workload,
    /// A `tenant`, with those below it.
    Tenant,
    /// A `changeset`, by its identity.
    Changeset,
    /// Every tenant and every node: for whoever reads the root.
    Cluster,
}

/// What it was found to be, at the point where the asker's reach was judged.
#[derive(Clone, Debug)]
pub enum About {
    /// As every read shows it.
    Object { id: Id, shown: Json },
    Tenant { id: Id, path: String },
    Changeset { id: Id, index: Index },
    Cluster,
}

/// Who asks, and about what they may. It keeps their turn until it is dropped, so the reads that
/// make the answer are counted as theirs; it holds no reader, and is good for one answer.
pub struct Asker {
    actor: Id,
    about: About,
    tops: Vec<Id>,
    root: bool,
    _turn: Turn,
}

impl Asker {
    pub fn actor(&self) -> Id {
        self.actor
    }

    pub fn about(&self) -> &About {
        &self.about
    }

    /// Whether they read the root, and so every tenant and node.
    pub fn root(&self) -> bool {
        self.root
    }

    /// Whether they may read a tenant, given it and those above it.
    pub fn sees(&self, above: &[Id]) -> bool {
        self.root || self.tops.iter().any(|top| above.contains(top))
    }

    /// Whether they may read objects of a kind, by its name: a secret only through the root. No
    /// tenant declares a kind by a name that the root's kinds have.
    pub fn sees_kind(&self, kind: &str) -> bool {
        self.root || kind != "secret"
    }
}

fn unknown_token() -> Reply {
    refusal(401, "A0100", "the token is unknown or has expired")
}

/// A read's view of what its proof allows, for the catalog's rendering.
struct View<'p> {
    reach: &'p Reach,
}

impl View<'_> {
    fn sees(&self, c: &Catalog<'_>, tenant: Id, kind: Id) -> Result<bool, String> {
        Ok(covers(c, self.reach, tenant)? && (self.reach.root || !is_secret_kind(c, kind)?))
    }

    fn render(&self, c: &Catalog<'_>, row: &Row) -> Result<Json, String> {
        c.render(row, &|t, k| self.sees(c, t, k))
    }

    /// Whether a row in the proven tenant may be read: a secret object only through the root.
    /// The tenant itself is the proof's to test, and is not tested again here.
    fn readable(&self, c: &Catalog<'_>, row: &Row) -> Result<(), Fail> {
        if self.reach.root || !is_secret_kind(c, row.kind)? { Ok(()) } else { Err(Fail::Hidden) }
    }
}

/// Runs a read at the proof's read point.
fn run(p: &ReadProof<'_>, f: impl FnOnce(&Catalog<'_>, &View<'_>) -> Result<Json, Fail>) -> Reply {
    reply(within(p, f))
}

fn within<T>(p: &ReadProof<'_>, f: impl FnOnce(&Catalog<'_>, &View<'_>) -> Result<T, Fail>) -> Result<T, Fail> {
    let guard = p.reader.lock().unwrap_or_else(PoisonError::into_inner);
    let view = View { reach: &p.reach };
    tokio::task::block_in_place(|| {
        let c = Catalog::open(&**guard)?;
        f(&c, &view)
    })
}

/// The entry of a changeset, and its tenant. Its identity has the time it was made at, and it was
/// written with no other turn between, so its entry is among the first since.
fn entry_of(c: &Catalog<'_>, changeset: Id) -> Result<Option<(Index, Id)>, Fail> {
    const NEAR: u64 = 100;
    let mut ms = [0; 8];
    ms[2..].copy_from_slice(&changeset.0[..6]);
    let from = rd(c.r.index_at(i64::from_be_bytes(ms) - 1))?.map_or(1, |i| i.0 + 1);
    for i in from..=c.r.point().index.0.min(from + NEAR) {
        if let Some(e) = rd(c.r.entry(Index(i)))?
            && matches!(e.body, Body::Changeset { id, .. } if id == changeset)
            && e.verdict == Verdict::Applied
        {
            return Ok(Some((e.index, e.tenant)));
        }
    }
    Ok(None)
}

/// The tenant a proof is of, when it is of a tenant and not of an object.
fn tenant_of(p: &ReadProof<'_>) -> Result<Id, Fail> {
    match &p.target {
        Target::Tenant { id, .. } => Ok(*id),
        Target::Object { .. } => Err(Fail::Bad("the query needs tenant".into())),
    }
}

/// The object a query names: the proof's own, by identity, or by kind and name in its tenant.
fn object_of(c: &Catalog<'_>, view: &View<'_>, p: &ReadProof<'_>, q: &Query) -> Result<Row, Fail> {
    let row = match &p.target {
        Target::Object { row, .. } => (**row).clone(),
        Target::Tenant { id, .. } => {
            let kind = c.kind_row(*id, need(q, "kind")?)?.ok_or(Fail::Hidden)?;
            c.find(*id, kind.id, need(q, "name")?)?.ok_or(Fail::Hidden)?
        }
    };
    view.readable(c, &row)?;
    Ok(row)
}

/// An object as it was at an index before the read point, by its history: a second reader there
/// would be a second connection held by one turn.
fn as_of(c: &Catalog<'_>, id: Id, at: Index) -> Result<Option<Row>, Fail> {
    let mut after = None;
    loop {
        let p = rd(c.r.history(id, Page { after: after.take(), limit: 32 }))?;
        if let Some(row) = p.items.into_iter().find(|r| r.index <= at) {
            return Ok(Some(row));
        }
        match p.next {
            Some(n) => after = Some(n),
            None => return Ok(None),
        }
    }
}

/// The tenants at and below one, live, nearest first.
fn subtree(c: &Catalog<'_>, t: Id) -> Result<Vec<Id>, Fail> {
    let mut out = vec![t];
    let mut i = 0;
    while i < out.len() {
        let at = out[i];
        for row in all(|p| c.r.list(at, c.tenant_kind, p))? {
            if row.id != c.root && row.state == State::Live {
                out.push(row.id);
            }
        }
        i += 1;
    }
    Ok(out)
}

impl Reads {
    /// The one public item with a store type parameter. `auth` is the server's credentials:
    /// admission makes the reads with the `Auth` it enrols (`Admission::reads`). `writes` is
    /// admission's queue, whose figures `status` shows.
    pub fn new<S: Store>(store: Arc<S>, auth: Arc<Auth>, writes: Queue) -> Reads {
        Reads { store: boxed(store), auth, turns: Queue::new(TURNS, EACH), writes }
    }

    /// The one way into a read: the actor a request's token is, and its turn, which it holds
    /// until its last reader is closed. It waits in the tenant the token is for.
    async fn turn(&self, token: &str) -> Result<(Turn, Actor), Reply> {
        let Some(actor) = self.auth.check(token) else { return Err(unknown_token()) };
        let place = Place { path: actor.line().to_owned(), actor: id_text(actor.id()) };
        match tokio::time::timeout(PATIENCE, self.turns.turn(&place, Some(WAITING))).await {
            // The token again: one removed while its read waited reads nothing.
            Ok(Ok(turn)) => Ok((turn, self.auth.again(&actor).ok_or_else(unknown_token)?)),
            Ok(Err(over)) => Err(over.reply(&actor, "reads waiting")),
            Err(_) => Err(refusal(503, "S0503", &format!("this read had no turn within {} s; try it again", PATIENCE.as_secs()))),
        }
    }

    /// A read for a request: the token is checked against the server's credentials, a proof
    /// is made for the actor it is, and the read is made with it. The proof ends with the call.
    pub async fn read(&self, which: Read, token: &str, q: &Query) -> Reply {
        let (_turn, actor) = match self.turn(token).await {
            Ok(t) => t,
            Err(r) => return r,
        };
        let p = match self.prove(&actor, q).await {
            Ok(p) => p,
            Err(r) => return r,
        };
        match which {
            Read::Object => self.object(&p, q).await,
            Read::Objects => self.objects(&p, q).await,
            Read::History => self.history(&p, q).await,
            Read::Referrers => self.referrers(&p, q).await,
            Read::Kinds => self.kinds(&p, q).await,
            Read::Changesets => self.changesets(&p, q).await,
            Read::Decisions => self.decisions(&p, q).await,
            Read::Diff => self.diff(&p, q).await,
            Read::Usage => self.usage(&p, q).await,
            Read::Files => self.files(&p, q).await,
            Read::Secrets => self.secrets(&p, q).await,
        }
    }

    /// Judges who asks about what, for an answer that another crate makes from the controllers and
    /// from what nodes say. What that crate reads after this is at a later point: a right that was
    /// taken away between the two is as if the question had come a moment earlier. What is not
    /// theirs to read is `hidden`, as in every read.
    pub async fn ask(&self, token: &str, of: Of, q: &Query) -> Result<Asker, Reply> {
        let (turn, actor) = self.turn(token).await?;
        if q.contains_key("at") || q.contains_key("to") {
            return Err(refusal(400, "A0400", "this is answered as of now, and at no other index"));
        }
        let (about, reach) = match of {
            Of::Object | Of::Workload | Of::Tenant => {
                let mut q = q.clone();
                if of == Of::Workload {
                    q.insert("kind".into(), "workload".into());
                }
                let p = self.prove(&actor, &q).await?;
                let about = within(&p, |c, v| {
                    if of == Of::Tenant {
                        return Ok(About::Tenant { id: tenant_of(&p)?, path: p.path().to_owned() });
                    }
                    let row = object_of(c, v, &p, &q)?;
                    let (kind, _) = c.kind_of(&row)?;
                    if of == Of::Workload && (kind.name != "workload" || kind.tenant != c.root) {
                        return Err(Fail::Bad(format!("{} is a {} and not a workload", row.name, kind.name)));
                    }
                    Ok(About::Object { id: row.id, shown: v.render(c, &row)? })
                });
                (about.map_err(fail_reply)?, p.reach)
            }
            Of::Changeset | Of::Cluster => {
                let r = self.reader(&actor, None).await.map_err(fail_reply)?;
                let judged = tokio::task::block_in_place(|| -> Result<(About, Reach), Fail> {
                    let c = Catalog::open(&*r)?;
                    let reach = reach(&c, &actor)?.ok_or(Fail::Hidden)?;
                    if of == Of::Cluster {
                        return Ok((About::Cluster, reach));
                    }
                    let id = need(q, "changeset")?;
                    let id = parse_id(id).ok_or_else(|| Fail::Bad(format!("changeset {id:?} is not an identity")))?;
                    let (index, tenant) = entry_of(&c, id)?.ok_or(Fail::Hidden)?;
                    if covers(&c, &reach, tenant)? { Ok((About::Changeset { id, index }, reach)) } else { Err(Fail::Hidden) }
                });
                judged.map_err(fail_reply)?
            }
        };
        if of == Of::Cluster && !reach.root {
            return Err(refusal(403, "A0101", "this is about every tenant and every node, and needs a token that reads the root"));
        }
        Ok(Asker { actor: actor.id(), about, tops: reach.tops().collect(), root: reach.root, _turn: turn })
    }

    async fn reader(&self, actor: &Actor, at: Option<&String>) -> Result<Box<dyn Reader>, Fail> {
        let r = match at {
            Some(s) => {
                let i = parse_index(s).ok_or_else(|| Fail::Bad(format!("{s:?} is not an index")))?;
                self.store.at(i, actor.id()).await
            }
            None => self.store.latest(actor.id()).await,
        };
        r.map_err(|e| match e {
            StoreError::NotYet => Fail::Bad("that index is not applied yet".into()),
            StoreError::NotLeader { .. }
            | StoreError::Unknown
            | StoreError::TooLarge
            | StoreError::Busy
            | StoreError::Stopped
            | StoreError::Engine(_) => {
                Fail::Fault(format!("the store cannot read: {e:?}"))
            }
        })
    }

    /// Proves that an actor may make the read a query names: of the tenant `tenant`, or of the
    /// object `id` and its tenant, at the point `at` (or `to`, for a diff), else the latest.
    /// The actor's reach is read at the latest point. Every failure is `hidden`.
    async fn prove<'a>(&self, actor: &'a Actor, q: &Query) -> Result<ReadProof<'a>, Reply> {
        let at = q.get("at").or_else(|| q.get("to"));
        let mut reader = self.reader(actor, None).await.map_err(fail_reply)?;
        let reach = tokio::task::block_in_place(|| reach(&Catalog::open(&*reader)?, actor)).map_err(|e| fail_reply(e.into()))?;
        if at.is_some() {
            // One connection at a time: with two, turns could each hold one and wait for another.
            drop(reader);
            reader = self.reader(actor, at).await.map_err(fail_reply)?;
        }
        let tested = tokio::task::block_in_place(|| -> Result<(Reach, Target), Fail> {
            let c = Catalog::open(&*reader)?;
            let target = match (q.get("id"), q.get("tenant")) {
                (Some(id), _) => {
                    let id = parse_id(id).ok_or_else(|| Fail::Bad(format!("id {id:?} is not an identity")))?;
                    match c.get(id)? {
                        Some(row) => {
                            let path = c.tenant_path(row.tenant)?;
                            Some(Target::Object { row: Box::new(row), path })
                        }
                        None => None,
                    }
                }
                (None, Some(path)) => c.tenant_id(path)?.map(|id| Target::Tenant { id, path: path.clone() }),
                (None, None) => return Err(Fail::Bad("the query needs tenant or id".into())),
            };
            let tenant = target.as_ref().map(|t| match t {
                Target::Tenant { id, .. } => *id,
                Target::Object { row, .. } => row.tenant,
            });
            // The scope test. The break `break-proof` gives the proof without it.
            #[cfg(not(feature = "break-proof"))]
            let ok = match (&reach, tenant) {
                (Some(r), Some(t)) => covers(&c, r, t)?,
                (Some(_), None) | (None, Some(_) | None) => false,
            };
            #[cfg(feature = "break-proof")]
            let ok = tenant.is_some();
            match (ok, reach, target) {
                (true, Some(r), Some(t)) => Ok((r, t)),
                (true | false, Some(_) | None, Some(_) | None) => Err(Fail::Hidden),
            }
        });
        let (reach, target) = tested.map_err(fail_reply)?;
        Ok(ReadProof::new(actor, reach, target, reader))
    }

    /// The figures of the store and of the two queues: for a root token only. The digest of the
    /// store reads all of it, so it is among them only when the query asks for it: `digest=1`.
    pub async fn status(&self, token: &str, q: &Query) -> Reply {
        let (_turn, actor) = match self.turn(token).await {
            Ok(t) => t,
            Err(r) => return r,
        };
        let actor = &actor;
        let r = match self.reader(actor, None).await {
            Ok(r) => r,
            Err(e) => return fail_reply(e),
        };
        let out = tokio::task::block_in_place(|| -> Result<Option<Json>, Fail> {
            let c = Catalog::open(&*r)?;
            let s = Sight::of(&c, actor)?;
            if actor.line() != "root" || !s.sees(&c, c.root)? {
                return Ok(None);
            }
            // `last` is the newest entry with a proposal, `change` the newest that changed state,
            // `digest` the store's digest at the read point (objects, references and requests).
            let p = c.r.point();
            let last = crate::catalog::last_entry(c.r)?;
            let mut figures = vec![("last".to_owned(), ix(last)), ("change".into(), ix(p.change))];
            if q.get("digest").is_some_and(|d| d == "1") {
                figures.push(("digest".into(), hex(&rd(c.r.digest())?.0)));
            }
            for (name, queue) in [("write", &self.writes), ("read", &self.turns)] {
                let f = queue.figures();
                figures.extend([
                    (format!("{name}_turns"), f.given.to_string()),
                    (format!("{name}_turn_median_us"), f.median.as_micros().to_string()),
                    (format!("{name}_turn_longest_us"), f.longest.as_micros().to_string()),
                    (format!("{name}s_waiting"), f.waiting.to_string()),
                    (format!("{name}s_refused"), f.refused.to_string()),
                ]);
            }
            Ok(Some(figures.into_iter().map(|(name, value)| json!({"name": name, "value": value})).collect()))
        });
        match out {
            Ok(Some(j)) => (200, j),
            Ok(None) => refusal(403, "A0101", "the cluster's own figures need a root token"),
            Err(f) => fail_reply(f),
        }
    }

    /// An operation on the cluster itself (a snapshot, a restore, a node or volume replaced, a
    /// secret adopted, the controllers listed): admin on the root through a root token, and
    /// then not built in this slice.
    pub async fn cluster_op(&self, token: &str) -> Reply {
        let (_turn, actor) = match self.turn(token).await {
            Ok(t) => t,
            Err(r) => return r,
        };
        let actor = &actor;
        let r = match self.reader(actor, None).await {
            Ok(r) => r,
            Err(e) => return fail_reply(e),
        };
        let admin = tokio::task::block_in_place(|| -> Result<bool, String> {
            let c = Catalog::open(&*r)?;
            Ok(actor.line() == "root" && Sight::of(&c, actor)?.root_admin(&c))
        });
        match admin {
            Ok(true) => refusal(501, "A0501", "this operation is not built in this release"),
            Ok(false) => refusal(403, "A0101", "the cluster's own operations need admin on the root through a root token"),
            Err(e) => fail_reply(e.into()),
        }
    }

    async fn object(&self, p: &ReadProof<'_>, q: &Query) -> Reply {
        run(p, |c, v| {
            let row = object_of(c, v, p, q)?;
            Ok(v.render(c, &row)?)
        })
    }

    async fn objects(&self, p: &ReadProof<'_>, q: &Query) -> Reply {
        run(p, |c, v| {
            let t = tenant_of(p)?;
            let kind = c.kind_row(t, need(q, "kind")?)?.ok_or(Fail::Hidden)?;
            if !v.reach.root && is_secret_kind(c, kind.id)? {
                return Err(Fail::Hidden);
            }
            let rows = all(|pg| c.r.list(t, kind.id, pg))?;
            let out: Result<Vec<Json>, String> = rows.iter().map(|r| v.render(c, r)).collect();
            Ok(Json::Array(out?))
        })
    }

    async fn history(&self, p: &ReadProof<'_>, q: &Query) -> Reply {
        run(p, |c, v| {
            let row = object_of(c, v, p, q)?;
            let revs = all(|pg| c.r.history(row.id, pg))?;
            let out: Result<Vec<Json>, String> = revs.iter().map(|r| v.render(c, r)).collect();
            Ok(Json::Array(out?))
        })
    }

    async fn referrers(&self, p: &ReadProof<'_>, q: &Query) -> Reply {
        // A page: at most `limit` (1 to 1,000, default 500) after the key `after`, a key being
        // "IDENTITY/FIELD/POS" of the referring object, its field and the position in it, as a
        // reply gives it. The total counts every referrer the actor sees, on every page.
        let limit = match q.get("limit") {
            None => 500,
            Some(s) => match s.parse::<usize>() {
                Ok(n) if (1..=1000).contains(&n) => n,
                _ => return reply(Err(Fail::Bad(format!("limit {s:?} is not a number from 1 to 1000")))),
            },
        };
        let after = match q.get("after") {
            None => None,
            Some(s) => match ref_key(s) {
                Some(k) => Some(k),
                None => return reply(Err(Fail::Bad(format!("after {s:?} is not a key from a reply: IDENTITY/FIELD/POS")))),
            },
        };
        run(p, |c, v| {
            let row = object_of(c, v, p, q)?;
            let mut seen = Vec::new();
            for rr in all(|pg| c.r.refs_to(row.id, pg))? {
                let Some(from) = c.get(rr.from)? else { continue };
                if !v.sees(c, from.tenant, from.kind)? {
                    continue;
                }
                seen.push(((from.id.0, rr.field.0, rr.r.pos), from, rr));
            }
            seen.sort_by_key(|a| a.0);
            let total = seen.len();
            let rest: Vec<_> = seen.into_iter().filter(|(k, ..)| after.is_none_or(|a| *k > a)).collect();
            let truncated = rest.len() > limit;
            let mut referrers = Vec::new();
            let mut next = None;
            for ((id, field, pos), from, rr) in rest.into_iter().take(limit) {
                let (_, def) = c.kind_of(&from)?;
                let key = format!("{}/{field}/{pos}", id_text(Id(id)));
                let mut b = c.brief(&from)?;
                if let Json::Object(m) = &mut b {
                    m.insert("through".into(), json!(Catalog::through(&def, rr.field, rr.r.pos)));
                    m.insert("key".into(), json!(key));
                }
                referrers.push(b);
                next = Some(key);
            }
            let mut out = json!({
                "object": c.brief(&row)?,
                "index": ix(c.r.point().index),
                "total": total,
                "referrers": referrers,
                "decisions": [],
                "truncated": truncated,
            });
            if truncated
                && let (Json::Object(m), Some(n)) = (&mut out, next)
            {
                m.insert("next".into(), json!(n));
            }
            Ok(out)
        })
    }

    async fn kinds(&self, p: &ReadProof<'_>, _q: &Query) -> Reply {
        run(p, |c, _v| {
            let t = tenant_of(p)?;
            let mut by_name: BTreeMap<String, Json> = BTreeMap::new();
            for tenant in c.chain(t)? {
                for k in all(|pg| c.r.list(tenant, c.kind_kind, pg))? {
                    if by_name.contains_key(&k.name) || k.state != State::Live {
                        continue;
                    }
                    let def = c.def(&k)?;
                    let mut m = def.to_json();
                    m.insert("id".into(), json!(Catalog::kind_rev_text(k.id, k.rev)));
                    m.insert("kind_id".into(), json!(id_text(k.id)));
                    m.insert("name".into(), json!(k.name));
                    m.insert("tenant".into(), json!(c.tenant_path(tenant)?));
                    m.insert("n".into(), json!(k.rev));
                    by_name.insert(k.name.clone(), Json::Object(m));
                }
            }
            Ok(json!({"tenant": p.path(), "index": ix(c.r.point().index), "kinds": by_name.into_values().collect::<Vec<_>>()}))
        })
    }

    async fn changesets(&self, p: &ReadProof<'_>, _q: &Query) -> Reply {
        run(p, |c, _v| {
            let t = tenant_of(p)?;
            let mut out = Vec::new();
            for i in 1..=c.r.point().index.0 {
                let Some(e) = rd(c.r.entry(Index(i)))? else { continue };
                if e.tenant != t || e.verdict != Verdict::Applied {
                    continue;
                }
                let (id, agent, diff, changes) = match &e.body {
                    Body::Changeset { id, agent, diff, changes } => (*id, *agent, *diff, *changes),
                    Body::Bootstrap { .. } | Body::Decision { .. } | Body::Finalize { .. } => continue,
                };
                let writer = c.get(e.actor)?.map(|w| w.name).unwrap_or_default();
                // An agent's changeset: the writer is its person, and the agent is named beside
                // it, by the actor object's display, "PERSON via AGENT".
                let shown = match agent.map(|a| c.get(a)).transpose()?.flatten() {
                    Some(a) => text_field(c, &c.kind_of(&a)?.0, &a, "display")?,
                    None => None,
                };
                let mut m = Map::new();
                m.insert("id".into(), json!(id_text(id)));
                m.insert("writer".into(), json!(writer));
                m.insert("writer_id".into(), json!(id_text(e.actor)));
                match &shown {
                    Some(d) => {
                        m.insert("agent".into(), json!(d.split_once(" via ").map_or(d.as_str(), |(_, a)| a)));
                        m.insert("actor".into(), json!(d));
                    }
                    None => {
                        m.insert("actor".into(), json!(writer));
                    }
                }
                if let Some(r) = e.request {
                    m.insert("request_id".into(), json!(id_text(r)));
                }
                m.insert("diff_hash".into(), json!(format!("sha256:{}", hex(&diff.0))));
                m.insert("changes".into(), json!(changes));
                m.insert("outcomes".into(), json!(changes));
                m.insert("index".into(), json!(ix(e.index)));
                out.push(Json::Object(m));
            }
            Ok(Json::Array(out))
        })
    }

    /// The decision entries written in a tenant after an index.
    async fn decisions(&self, p: &ReadProof<'_>, q: &Query) -> Reply {
        run(p, |c, _v| {
            let t = tenant_of(p)?;
            let from = match q.get("from") {
                Some(s) => parse_index(s).ok_or_else(|| Fail::Bad(format!("from {s:?} is not an index")))?,
                None => Index(0),
            };
            let mut out = Vec::new();
            for i in from.0 + 1..=c.r.point().index.0 {
                let Some(e) = rd(c.r.entry(Index(i)))? else { continue };
                if e.tenant != t || e.verdict != Verdict::Applied {
                    continue;
                }
                match &e.body {
                    Body::Decision { id, reason, read_at, .. } => {
                        out.push(json!({"id": id_text(*id), "reason": reason, "read_at": ix(*read_at), "index": ix(e.index)}))
                    }
                    Body::Bootstrap { .. } | Body::Changeset { .. } | Body::Finalize { .. } => {}
                }
            }
            Ok(json!({"tenant": p.path(), "from": ix(from), "index": ix(c.r.point().index), "decisions": out}))
        })
    }

    async fn diff(&self, p: &ReadProof<'_>, q: &Query) -> Reply {
        let Some(from_s) = q.get("from") else { return reply(Err(Fail::Bad("the query needs from".into()))) };
        run(p, |c, v| {
            let t = tenant_of(p)?;
            let from = parse_index(from_s).ok_or_else(|| Fail::Bad(format!("{from_s:?} is not an index")))?;
            let to = c.r.point().index;
            if from > to {
                return Err(Fail::Bad("from is after to".into()));
            }
            // Every object of the tenant that a change after `from` touched.
            let mut ids: Vec<Id> = Vec::new();
            let mut listed: HashSet<Id> = HashSet::new();
            let mut after = Some(from);
            while let Some(at) = after {
                let (batch, more) = match rd(c.r.changed(at, 1000))? {
                    Changes::All(batch) => (batch, false),
                    Changes::Part(batch) => (batch, true),
                };
                after = batch.last().map(|ch| ch.index).filter(|_| more);
                for ch in batch.iter().filter(|ch| ch.tenant == t) {
                    if listed.insert(ch.id) {
                        ids.push(ch.id);
                    }
                }
            }
            let mut objects = Vec::new();
            for id in ids {
                let old = as_of(c, id, from)?.filter(|r| r.state != State::Retired);
                let Some(new) = c.get(id)? else { continue };
                if !v.reach.root && is_secret_kind(c, new.kind)? {
                    continue;
                }
                let (krow, def) = c.kind_of(&new)?;
                let op = match (&old, new.state) {
                    (None, State::Retired) => continue,
                    (None, State::Live | State::Retiring) => "insert",
                    (Some(_), State::Retired) => "retire",
                    (Some(_), State::Live | State::Retiring) => "update",
                };
                let olds: HashMap<_, Value> =
                    old.as_ref().map(|o| Catalog::values(&def, o).into_iter().map(|(id, _, v)| (id, v)).collect()).unwrap_or_default();
                let mut fields = Vec::new();
                for (fid, name, val) in Catalog::values(&def, &new) {
                    let Some(ty) = def.by_id(fid).map(|f| &f.ty) else { continue };
                    match olds.get(&fid) {
                        Some(o) if *o == val => {}
                        Some(o) => fields.push(json!({"id": fid.0, "name": name, "old": display(ty, o), "new": display(ty, &val)})),
                        None if old.is_none() => fields.push(json!({"id": fid.0, "name": name, "new": display(ty, &val)})),
                        None => fields.push(json!({"id": fid.0, "name": name, "old": Json::Null, "new": display(ty, &val)})),
                    }
                }
                objects.push(json!({"op": op, "kind": krow.name, "name": new.name, "id": id_text(id), "fields": fields}));
            }
            Ok(json!({"tenant": p.path(), "from": {"index": ix(from)}, "to": {"index": ix(to)}, "objects": objects}))
        })
    }

    /// What the people's writes in a tenant and the tenants below it came to: for each, the
    /// entries and bytes charged to it, and who wrote most.
    async fn usage(&self, p: &ReadProof<'_>, _q: &Query) -> Reply {
        run(p, |c, _v| {
            let t = tenant_of(p)?;
            let tenants = subtree(c, t)?;
            let within: HashSet<Id> = tenants.iter().copied().collect();
            type Tally = (u64, u64, HashMap<Id, (u64, u64)>);
            let mut by: HashMap<Id, Tally> = HashMap::new();
            for i in 1..=c.r.point().index.0 {
                let Some(e) = rd(c.r.entry(Index(i)))? else { continue };
                if e.verdict != Verdict::Applied || !written(&e.body) || !within.contains(&e.tenant) {
                    continue;
                }
                let tally = by.entry(e.tenant).or_default();
                tally.0 += 1;
                tally.1 += u64::from(e.bytes);
                let a = tally.2.entry(e.actor).or_default();
                a.0 += 1;
                a.1 += u64::from(e.bytes);
            }
            let mut out = Vec::new();
            for tid in tenants {
                let shares = match by.get(&tid) {
                    None => Vec::new(),
                    Some((entries, bytes, actors)) => {
                        let mut heaviest = Vec::new();
                        for (aid, (n, b)) in actors {
                            let name = c.get(*aid)?.map(|w| w.name).unwrap_or_default();
                            heaviest.push((*b, name, *aid, *n));
                        }
                        heaviest.sort_by(|x, y| y.0.cmp(&x.0).then_with(|| x.1.cmp(&y.1)));
                        let heaviest: Vec<Json> = heaviest
                            .into_iter()
                            .map(|(b, name, aid, n)| json!({"actor": name, "id": id_text(aid), "entries": n, "bytes": b}))
                            .collect();
                        vec![json!({"share": "changes", "entries": entries, "bytes": bytes, "heaviest": heaviest})]
                    }
                };
                out.push(json!({"tenant": c.tenant_path(tid)?, "id": id_text(tid), "state": "live", "shares": shares}));
            }
            Ok(json!({"tenant": p.path(), "index": ix(c.r.point().index), "tenants": out}))
        })
    }

    /// A tenant's file contents: each one's digest, size and the workloads whose files use it,
    /// and the tenant's quota. Never a content's bytes.
    async fn files(&self, p: &ReadProof<'_>, _q: &Query) -> Reply {
        run(p, |c, _v| {
            let t = tenant_of(p)?;
            let fk = c.kind_row(c.root, "file_content")?.ok_or(Fail::Hidden)?;
            let wk = c.kind_row(c.root, "workload")?.ok_or(Fail::Hidden)?;
            let def = c.def(&fk)?;
            let int = |def: &KindDef, row: &Row, name: &str| {
                let raw = def.field(name).and_then(|f| row.fields.get(&f.id));
                if let Some(Ok(Value::Int(n))) = raw.map(decode) { n } else { 0 }
            };
            let tenant = c.get(t)?.ok_or(Fail::Hidden)?;
            let quota = int(&c.kind_of(&tenant)?.1, &tenant, "files");
            let mut held = 0;
            let mut contents = Vec::new();
            let mut after = None;
            loop {
                // A content is up to 700 KB, so they are read a few at a time.
                let page = rd(c.r.list(t, fk.id, Page { after: after.take(), limit: 32 }))?;
                for row in page.items.iter().filter(|r| r.state == State::Live) {
                    let mut workloads = Vec::new();
                    let mut files = 0;
                    for rr in all(|pg| c.r.refs_to(row.id, pg))? {
                        if let Some(from) = c.get(rr.from)?.filter(|f| f.kind == wk.id) {
                            files += 1;
                            workloads.push(from.name);
                        }
                    }
                    workloads.sort();
                    workloads.dedup();
                    let size = int(&def, row, "size");
                    held += size;
                    let digest = def.field("sha256").and_then(|f| row.fields.get(&f.id)).and_then(|raw| decode(raw).ok());
                    let sha256 = if let Some(Value::Str(s)) = digest { s } else { String::new() };
                    contents.push(json!({"name": row.name, "sha256": sha256, "size": size, "state": "live", "workloads": workloads, "files": files}));
                }
                match page.next {
                    Some(n) => after = Some(n),
                    None => break,
                }
            }
            Ok(json!({"tenant": p.path(), "index": ix(c.r.point().index), "quota": quota, "held": held, "contents": contents}))
        })
    }

    /// A tenant's secrets: names and the names of their fields, never a value (this slice keeps
    /// none).
    async fn secrets(&self, p: &ReadProof<'_>, _q: &Query) -> Reply {
        run(p, |c, _v| {
            let t = tenant_of(p)?;
            let Some(sk) = c.find(c.root, c.kind_kind, "secret")? else { return Ok(Json::Array(Vec::new())) };
            let def = c.def(&sk)?;
            let mut out = Vec::new();
            for row in all(|pg| c.r.list(t, sk.id, pg))? {
                let field = |name: &str| def.field(name).and_then(|f| row.fields.get(&f.id)).and_then(|raw| decode(raw).ok());
                let keys: Vec<Json> = match field("keys") {
                    Some(Value::List(l)) => l
                        .into_iter()
                        .filter_map(|v| match v {
                            Value::Str(s) => Some(json!(s)),
                            Value::Absent | Value::Int(_) | Value::Bool(_) | Value::List(_) | Value::Map(_) | Value::Record(_) => None,
                        })
                        .collect(),
                    Some(Value::Absent | Value::Int(_) | Value::Str(_) | Value::Bool(_) | Value::Map(_) | Value::Record(_)) | None => Vec::new(),
                };
                let version = match field("version") {
                    Some(Value::Int(n)) => n,
                    Some(Value::Absent | Value::Str(_) | Value::Bool(_) | Value::List(_) | Value::Map(_) | Value::Record(_)) | None => 0,
                };
                out.push(json!({"tenant": p.path(), "name": row.name, "id": id_text(row.id), "version": version, "fields": keys}));
            }
            Ok(Json::Array(out))
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_fault_is_told_as_one_and_not_in_its_words() {
        let (status, told) = reply(Err(Fail::from("tenant root/amber is missing".to_owned())));
        assert_eq!((status, told["code"].as_str()), (500, Some("S0500")));
        assert!(!told.to_string().contains("amber"), "{told}");
    }
}
