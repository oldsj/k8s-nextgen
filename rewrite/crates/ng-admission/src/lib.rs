//! The admission turn: a changeset evaluated into a proposal at one read point and committed;
//! a plan as the same with no commit; an approval as an evaluation kept for later; request IDs;
//! the bootstrap and finalize entries; enrollment; controllers' decisions; changes of secrets, by the
//! names of their fields and never a value (`secrets.rs`); and who is signed in at the gateways
//! (`signin.rs`).
//!
//! A write takes the request's bearer token, never an actor: the token is checked against the
//! server's credentials, the one `Auth` admission enrols and makes its reads with
//! (`Admission::reads`). It is authorised inside its turn, at the turn's read point: the token is
//! checked again against the credential file, then `Sight::may_write` tests the tenant path
//! against the token's line and the actor's grants (A0101, 403, the same for a tenant that does
//! not exist), then the changeset's own rules (P0402, P0401, P0704), quotas and budgets.
//!
//! One turn runs at a time, and a fair queue says whose is next (ADR 0022, `ng_authz::Queue`):
//! controllers and nodes' sessions wait beside the root's tenants, and a person in the tenant
//! they write to. A turn reads the store at its latest point, evaluates off the async
//! threads, and commits with that point's `change` as its base, so a proposal evaluated against
//! a store that moved is refused by the applier (`FailedStale`) and evaluated again. Admission
//! reaches the store only through the trait, boxed by `Admission::open`, the one public item
//! with a store type parameter; no public item returns a reader.
#![forbid(unsafe_code)]

mod canon;
mod decide;
mod enrol;
mod eval;
mod files;
mod gateway;
mod hands;
mod ledger;
mod names;
mod nodes;
mod quota;
mod registry;
mod release;
mod secrets;
mod shapes;
mod signin;
mod volumes;

pub use decide::{Decision, DecisionRow, Refused};
pub use files::content_bytes;
pub use gateway::{Members, gateway_of, tenants_of};
pub use hands::Hand;
// A crate that holds a controller may not name the crate that has it.
pub use ng_authz::{ended, rev_text, time, time_ms};
pub use release::actor_name;
pub use secrets::{Field, Made, Make, Own, SIGN_IN_KEY, Sealer, Sealing, SecretAsk, Vault, own_secret};
use enrol::tombstone;
use eval::{Changeset, Evaluation, Ids, Who};
use ledger::{Ledger, Seen, always_admitted, budget_field, spent};
use hands::Hands;
use ng_authz::{Actor, Auth, Catalog, MAX_TENANT_DEPTH, Place, Queue, Reads, Reply, Sight, Standing, hidden, id_text, ix, parse_id, refusal};
use ng_kinds::{Seed, Value, insert_fields};
use ng_model::{Body, Budget, Caller as ReadCaller, Committed, Fields, Gen, Hash, Id, Index, Op, Page, Proposal, Request, RowOp, State, Verdict};
use ng_storeapi::{Reader, Store, StoreError};
use serde::Deserialize;
use serde_json::{Map, Value as Json, json};
use sha2::{Digest, Sha256};
#[cfg(feature = "break-requests")]
use std::collections::HashMap;
use std::future::Future;
use std::io::Read;
use std::pin::Pin;
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

type Fut<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

const BUDGET: Budget = Budget { caller: ReadCaller::System, millis: 5000 };
/// How many times a turn evaluates again after the store moved under it.
const TRIES: usize = 5;
/// How many writes of one actor wait for a turn. One more is refused at once. A controller and
/// enrollment have no such limit: they are the platform's own, and each waits in its own place.
const WAITING: usize = 4;
/// How many writes of one actor are in hand, from its token's check to its answer: those that
/// wait and the one in its turn. Each may hold a body of 8 MiB.
const IN_HAND: usize = WAITING + 1;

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
    /// The node that the changeset removes. No body says so: it is [`Admission::remove_node`]'s.
    #[serde(skip)]
    removes: Option<String>,
}

/// How often the platform looks by itself whether the credential file has changed or a line of it
/// has run out, and how long an enrollment that was not written waits for its next try.
const LOOK: Duration = Duration::from_secs(1);

/// How the last enrollment ended.
#[derive(Default)]
struct Enrolled {
    /// The credential file as it stood. None: there was no enrollment yet.
    file: Option<Standing>,
    /// While a line waits for its tenant, what is over for the end of what refers to it, or an
    /// entry was not written: the store's last change it was tried at.
    tried: Option<Index>,
    /// When its entry was not written.
    failed: Option<Instant>,
    /// What was said then, so that it is said once.
    said: Vec<String>,
}

/// What a turn is asked, beside what is in its input.
#[derive(Clone, Copy)]
enum Asks<'a> {
    Changeset,
    Secret(&'a SecretAsk<'a>),
    SignIn(&'a signin::Ask),
}

impl<'a> Asks<'a> {
    fn secret(self) -> Option<&'a SecretAsk<'a>> {
        match self {
            Asks::Secret(ask) => Some(ask),
            Asks::Changeset | Asks::SignIn(_) => None,
        }
    }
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

/// What a turn's evaluation ends in: an answer, or a proposal to commit, the reply it gets once
/// applied (without its index, which the commit gives), and what becomes of secrets' values.
enum Step {
    Answer(Reply),
    Commit { proposal: Box<Proposal>, reply: Json, values: secrets::After },
}

struct Inner {
    engine: Box<dyn Engine>,
    seed: Seed,
    auth: Arc<Auth>,
    reads: Reads,
    writes: Queue,
    hands: Hands,
    ledger: std::sync::Mutex<Ledger>,
    enrolled: std::sync::Mutex<Enrolled>,
    /// Held by the one request that enrols; those that find it held wait, and then find it done.
    enrolling: tokio::sync::Mutex<()>,
    requests: Requests,
    vault: OnceLock<Arc<dyn Vault>>,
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

/// The place of what the platform writes for itself: beside the root's tenants, not in one.
fn own(name: &str) -> Place {
    Place { path: "root".into(), actor: name.to_owned() }
}

/// Where a person's or an agent's write waits, told with no read of the store: in the tenant it
/// names when the token's lines may let it write there, else in the tenant the token is for,
/// where its turn refuses it. Below its own tenant it waits no deeper than a turn has found a
/// tenant, so a token gains nothing by naming tenants that are not there.
fn place(writes: &Queue, who: &Actor, tenant: &str) -> Place {
    let own = who.line();
    let path = if who.may_reach(tenant) { writes.known(own, tenant) } else { own };
    Place { path: path.to_owned(), actor: id_text(who.id()) }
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
        StoreError::Unknown | StoreError::TooLarge | StoreError::NotYet | StoreError::Stopped => fault(&format!("the store failed: {e:?}")),
        StoreError::Engine(_) => ng_authz::fault(&format!("the store failed: {e:?}")),
    }
}

fn refused(rejections: &[eval::Rejection]) -> Reply {
    let list: Vec<Json> = rejections.iter().map(eval::Rejection::json).collect();
    let first = list.first().and_then(|r| r["message"].as_str()).unwrap_or("refused").to_owned();
    (409, json!({"error": first, "rejections": list}))
}

/// Adds a turn's warnings to its answer, when it has any.
fn warned(mut reply: Json, warnings: &[eval::Rejection]) -> Json {
    if !warnings.is_empty() {
        reply["warnings"] = Json::Array(warnings.iter().map(eval::Rejection::warning).collect());
    }
    reply
}

/// The same, and its notes: what a plan says, and the apply that it is the plan of.
fn told(mut reply: Json, ev: &Evaluation) -> Json {
    if !ev.notes.is_empty() {
        reply["notes"] = Json::Array(ev.notes.clone());
    }
    warned(reply, &ev.warnings)
}

fn one_refusal(code: &'static str, object: &str, msg: String) -> Reply {
    refused(&[eval::Rejection { code, object: object.to_owned(), kind: String::new(), field: None, message: msg }])
}

/// A request's content: what was asked, so the same request ID with other content is told apart.
fn content(mode: Mode, input: &Input) -> Hash {
    let mut doc = json!({"op": mode.op(), "tenant": input.tenant, "changeset": input.changeset, "approval": input.approval, "for": input.for_person});
    if let Some(node) = &input.removes {
        doc["removes"] = json!(node);
    }
    Hash(Sha256::digest(doc.to_string().as_bytes()).into())
}

impl Admission {
    /// Opens admission on a store with this release's seed: writes the bootstrap entry of an empty
    /// store, or brings an older one to this release in one finalize entry (ADR 0020), then
    /// enrolls the credential file's lines. A store this release may not serve is refused with a
    /// code, and nothing is written. An enrollment that the store refuses is told in the log and does
    /// not keep the server from starting: nothing is given by one that did not happen. `auth` is the
    /// server's credentials, the one `Auth` both admission and the reads (`Admission::reads`) check
    /// tokens against.
    pub async fn open<S: Store>(store: Arc<S>, auth: Arc<Auth>) -> Result<Admission, String> {
        Admission::open_with(store, auth, ng_kinds::seed()?).await
    }

    /// `open` with a seed given: another release's, for a test of what a release may bring.
    pub async fn open_with<S: Store>(store: Arc<S>, auth: Arc<Auth>, seed: Seed) -> Result<Admission, String> {
        let writes = Queue::new(1, 1);
        let reads = Reads::new(Arc::clone(&store), Arc::clone(&auth), writes.clone());
        let a = Admission {
            inner: Arc::new(Inner {
                engine: Box::new(Boxed(store)),
                seed,
                auth,
                reads,
                writes,
                hands: Hands::default(),
                ledger: std::sync::Mutex::new(Ledger::default()),
                enrolled: std::sync::Mutex::new(Enrolled::default()),
                enrolling: tokio::sync::Mutex::new(()),
                requests: Requests::default(),
                vault: OnceLock::new(),
            }),
        };
        a.carry_forward().await?;
        a.enrol().await.map_err(|(_, j)| format!("enrollment: {j}"))?;
        Ok(a)
    }

    /// Gives admission who keeps the values of secrets, once, before the first request. Values that
    /// the store has recorded as destroyed go now. Without one, no secret has a value and none is
    /// written.
    pub async fn keep_values(&self, vault: Arc<dyn Vault>) -> Result<(), String> {
        loop {
            match self.evaluate(|r, _| secrets::sweep(&Catalog::open(r)?, &*vault)).await {
                Ok(Some(done)) => break done?,
                Ok(None) => {}
                Err(e) => return Err(format!("the store: {e:?}")),
            }
        }
        self.inner.vault.set(vault).map_err(|_| "admission has its values already".to_owned())
    }

    fn vault(&self) -> &dyn Vault {
        self.inner.vault.get().map_or(&secrets::NoVault as &dyn Vault, |v| &**v)
    }

    /// What this release would do to a store at a read point, one line for each thing it brings,
    /// none for a store it serves as it is; or every reason it refuses the store. It writes
    /// nothing, so a server asks it of a read-only copy before it opens the store itself.
    pub fn judge(r: &dyn Reader, seed: &Seed) -> Result<Vec<String>, String> {
        Ok(match release::judge(r, seed, 0)? {
            release::Due::Nothing => Vec::new(),
            release::Due::Bootstrap => vec!["the store is empty and takes the seed".into()],
            release::Due::Finalize { plan, .. } => plan,
        })
    }

    async fn carry_forward(&self) -> Result<(), String> {
        for _ in 0..TRIES {
            let r = self.inner.engine.latest().await.map_err(|e| format!("the store: {e:?}"))?;
            let ms = self.inner.engine.now().0;
            let due = tokio::task::block_in_place(|| release::judge(&*r, &self.inner.seed, ms))?;
            drop(r);
            let entry = match due {
                release::Due::Nothing => return Ok(()),
                release::Due::Bootstrap => release::bootstrap(&self.inner.seed, ms)?,
                release::Due::Finalize { entry, .. } => *entry,
            };
            let c = self.inner.engine.commit(entry).await.map_err(|e| format!("the release's entry: {e:?}"))?;
            match c.verdict {
                Verdict::Applied => return Ok(()),
                Verdict::FailedStale => continue,
                Verdict::Replayed | Verdict::FailedRequest | Verdict::FailedPrev | Verdict::FailedIdentity | Verdict::FailedName | Verdict::FailedHeld => {
                    return Err(format!("P0517: the release's entry was {:?} at index {}, and nothing of it was written", c.verdict, c.index.0));
                }
            }
        }
        Err("the store kept moving under the release's entry".into())
    }

    /// Evaluates at the store's newest point, given a reader there and the time. The reader is let
    /// go before the commit that may follow, which the store tests by `base`: one held across the
    /// commit keeps SQLite's write-ahead log from restarting, and past 16 MiB of log the applier
    /// then checkpoints after every commit. None: the store ended the reader before its time was
    /// up, as it does when others' readers keep its log from being cut, and it is to be done again.
    async fn evaluate<T>(&self, f: impl FnOnce(&dyn Reader, (i64, i64)) -> Result<T, String>) -> Result<Option<Result<T, String>>, StoreError> {
        let r = self.inner.engine.latest().await?;
        let since = Instant::now();
        let now = self.inner.engine.now();
        Ok(tokio::task::block_in_place(|| {
            let made = f(&*r, now);
            let early = since.elapsed() < Duration::from_millis(BUDGET.millis.into());
            let again = early && made.as_ref().is_err_and(|e| ended(e));
            (!again).then_some(made)
        }))
    }

    /// Writes a controller's decision, checked in the turn against its declaration, the objects it
    /// was decided from and the memory of the nodes it places on, or refuses it with a code and
    /// writes nothing. What it has made of the controller's own secrets is sealed before its entry,
    /// and goes when the store answers that the entry was not written. Gives the index it was
    /// applied at.
    pub async fn decide(&self, d: &Decision) -> Result<Index, Refused> {
        let fault = |e: String| Refused { code: "S0500", message: e };
        let busy = |e: StoreError| Refused { code: "S0503", message: format!("the store: {e:?}") };
        let place = own(&format!("controller:{}", d.controller));
        let over = |o: ng_authz::OverShare| Refused { code: "Q0101", message: format!("{} decisions wait", o.waiting) };
        let _turn = self.inner.writes.turn(&place, None).await.map_err(over)?;
        let vault = self.vault();
        for _ in 0..TRIES {
            let made = self.evaluate(|r, (ms, _)| match decide::evaluate(&Catalog::open(r)?, vault, d, ms) {
                Ok(p) => Ok(Ok(p)),
                Err(decide::Refusal::Rule(r)) => Ok(Err(r)),
                Err(decide::Refusal::Fault(e)) => Err(e),
            });
            let Some(made) = made.await.map_err(busy)? else { continue };
            let (entry, values) = made.map_err(fault)??;
            let decide::Values { made, gone } = values;
            for (n, (version, own)) in made.iter().zip(&d.own).enumerate() {
                if let Err(e) = vault.make(version, own, &d.controller).await {
                    take_back(vault, &made[..n]);
                    return Err(fault(format!("a version of the secret {} could not be made and sealed: {e}", own.name)));
                }
            }
            let c = self.inner.engine.commit(entry).await.map_err(|e| {
                if never_written(&e) {
                    take_back(vault, &made);
                }
                busy(e)
            })?;
            if c.verdict == Verdict::Applied {
                made.iter().for_each(|made| vault.recorded(made.secret, made.version));
                for (secret, n) in gone {
                    // The next start tries again (`keep_values`).
                    if let Err(e) = tokio::task::block_in_place(|| vault.remove(secret, Some(n))) {
                        eprintln!("ng-admission: a value that is to go is still there, at index {}: {e}", ix(c.index));
                    }
                }
            } else {
                take_back(vault, &made);
            }
            match c.verdict {
                Verdict::Applied => return Ok(c.index),
                Verdict::FailedStale => continue,
                Verdict::Replayed | Verdict::FailedRequest | Verdict::FailedPrev | Verdict::FailedIdentity | Verdict::FailedName | Verdict::FailedHeld => {
                    return Err(fault(format!("the store failed the entry at index {}: {:?}", c.index.0, c.verdict)));
                }
            }
        }
        Err(Refused { code: "S0503", message: "the store kept moving under the evaluation".into() })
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

    /// Enrolls the credential file's lines when the file changed or a line of it ran out since the
    /// last enrollment, or when something waited for the store to move and it has. Cheap when
    /// neither: the API calls it at every request, before the request's own read or turn.
    ///
    /// One request enrolls for all that wait. It looks first without a turn, and takes one only
    /// when there is something to write: a line that waits for its tenant while others write
    /// would else cost each request a turn.
    ///
    /// An entry that is not written is said in the log and tried again, and is no error: each
    /// request's own right rests on the file, the line's binding and the grant (`ng-authz`). Only a
    /// store that cannot be read is one.
    pub async fn enrol(&self) -> Result<(), Reply> {
        if self.settled(None) {
            return Ok(());
        }
        let _alone = self.inner.enrolling.lock().await;
        let mut turn = None;
        let mut last = None;
        for _ in 0..=2 * TRIES {
            let looks = turn.is_none();
            let found = self.evaluate(|r, (ms, _)| {
                let at = r.point().change;
                if looks && self.settled(Some(at)) {
                    return Ok(None);
                }
                let (file, lines) = self.inner.auth.lines();
                Ok(Some((at, file, enrol::next(&Catalog::open(r)?, &lines, ms)?)))
            });
            let Some(found) = found.await.map_err(|e| store_fault(&e))? else { continue };
            let Some((at, file, next)) = found.map_err(|e| ng_authz::fault(&e))? else { return Ok(()) };
            let Some(p) = next.proposal else {
                self.enrolled(file, next.waiting.then_some(at), None, next.notes);
                return Ok(());
            };
            if turn.is_none() {
                // What it writes is found again in the turn, at the turn's read point.
                turn = Some(self.inner.writes.turn(&own("enroll"), None).await.map_err(|_| fault("enrollment has no turn"))?);
                continue;
            }
            match self.inner.engine.commit(p).await {
                Ok(c) if matches!(c.verdict, Verdict::Applied | Verdict::FailedStale) => last = Some((file, at)),
                Ok(c) => {
                    self.not_enrolled(file, at, &format!("the store refused its entry: {:?}", c.verdict));
                    return Ok(());
                }
                // It may do so at the same change of the store.
                Err(e) => {
                    self.not_enrolled(file, Index(0), &format!("the store did not take its entry: {e:?}"));
                    return Ok(());
                }
            }
        }
        if let Some((file, at)) = last {
            self.not_enrolled(file, at, "it did not settle");
        }
        Ok(())
    }

    fn not_enrolled(&self, file: Standing, at: Index, why: &str) {
        let said = format!("enrollment: {why}. What the credential file changed is not in the store yet, and is tried again; no right rests on it");
        self.enrolled(file, Some(at), Some(Instant::now()), vec![said]);
    }

    fn enrolled(&self, file: Standing, tried: Option<Index>, failed: Option<Instant>, said: Vec<String>) {
        let mut st = self.inner.enrolled.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        for new in said.iter().filter(|n| !st.said.contains(n)) {
            eprintln!("{new}");
        }
        *st = Enrolled { file: Some(file), tried, failed, said };
    }

    /// Whether the credential file as it stands now is enrolled, but for what the last enrollment
    /// could not do at this change of the store, or a moment ago.
    fn settled(&self, at: Option<Index>) -> bool {
        let file = self.inner.auth.standing();
        let st = self.inner.enrolled.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        st.file == Some(file) && (st.tried.is_none() || st.tried == at || st.failed.is_some_and(|t| t.elapsed() < LOOK))
    }

    /// Enrolls by itself, with nobody asking anything: a right that has ended takes the sign-ins
    /// that rest on it with it. At rest it costs one look at the file's stamp each second, and reads
    /// no store: what waits for the store to move waits for a request, which is what moves it.
    pub async fn keep_enrolled(self) {
        loop {
            tokio::time::sleep(LOOK).await;
            let due = {
                let file = self.inner.auth.standing();
                let st = self.inner.enrolled.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                st.file != Some(file) || st.failed.is_some()
            };
            if due && let Err((_, e)) = self.enrol().await {
                eprintln!("enrollment: {e}");
            }
        }
    }

    /// Takes one of an actor's places for a write in hand, before the request's body is read.
    /// The place is given back when the hand is dropped, once the request is answered.
    pub fn hold(&self, token: &str) -> Result<Hand, Reply> {
        let Some(who) = self.inner.auth.check(token) else { return Err(unknown_token()) };
        self.inner.hands.take(who.id(), IN_HAND).map_err(|has| self.inner.writes.refuse(has).reply(&who, "writes in hand"))
    }

    /// Each write takes the request's bearer token, checked against the server's credentials,
    /// never an actor the caller made.
    pub async fn apply(&self, token: &str, body: &[u8]) -> Reply {
        self.write(Mode::Apply, token, body).await
    }

    pub async fn plan(&self, token: &str, body: &[u8]) -> Reply {
        self.write(Mode::Plan, token, body).await
    }

    pub async fn approve(&self, token: &str, body: &[u8]) -> Reply {
        self.write(Mode::Approve, token, body).await
    }

    async fn write(&self, mode: Mode, token: &str, body: &[u8]) -> Reply {
        let Some(who) = self.inner.auth.check(token) else { return unknown_token() };
        match serde_json::from_slice(body) {
            Ok(input) => self.turn(mode, &who, input, Asks::Changeset).await,
            Err(e) => bad(&format!("the request body: {e}")),
        }
    }

    /// Lets in the browser that shows a code, as the person whose token this is; or, for a plan, says
    /// what that would do.
    pub async fn admit_sign_in(&self, token: &str, code: String, request_id: Id, plan: bool) -> Reply {
        self.sign_in(if plan { Mode::Plan } else { Mode::Apply }, token, &signin::Ask::Admit(code), request_id).await
    }

    /// Ends one of the sign-ins of the person whose token this is.
    pub async fn end_sign_in(&self, token: &str, id: Id, request_id: Id) -> Reply {
        self.sign_in(Mode::Apply, token, &signin::Ask::End(id), request_id).await
    }

    async fn sign_in(&self, mode: Mode, token: &str, ask: &signin::Ask, request_id: Id) -> Reply {
        let Some(who) = self.inner.auth.check(token) else { return unknown_token() };
        let input = Input { tenant: "root".into(), request_id: Some(id_text(request_id)), changeset: None, approval: None, for_person: None, removes: None };
        self.turn(mode, &who, input, Asks::SignIn(ask)).await
    }

    /// Removes a node, whether it has joined or not: its object, the record of its session with its
    /// key, and its facts, in one entry; or, for a plan, says what that would do. For an admin of the
    /// root. The answer has what stops there and the volumes whose data stays on the machine.
    pub async fn remove_node(&self, token: &str, name: &str, request_id: String, plan: bool) -> Reply {
        let Some(who) = self.inner.auth.check(token) else { return unknown_token() };
        let changeset = json!({"changes": [{"op": "delete", "kind": nodes::KIND, "name": name}]});
        let input = Input { tenant: "root".to_owned(), request_id: Some(request_id), changeset: Some(changeset), approval: None, for_person: None, removes: Some(name.to_owned()) };
        self.turn(if plan { Mode::Plan } else { Mode::Apply }, &who, input, Asks::Changeset).await
    }

    /// Makes a version of a secret and moves what reads it, moves it alone, or destroys a version;
    /// or, for a plan, says what that would do. The values are sealed in the turn, once it is judged
    /// and before its entry is written, so a version the store names is always there.
    pub async fn secret(&self, token: &str, ask: &SecretAsk<'_>, plan: bool) -> Reply {
        let Some(who) = self.inner.auth.check(token) else { return unknown_token() };
        if self.inner.vault.get().is_none() {
            return fault("no values are kept here");
        }
        let input = Input { tenant: ask.tenant.clone(), request_id: Some(ask.request_id.clone()), changeset: None, approval: None, for_person: None, removes: None };
        self.turn(if plan { Mode::Plan } else { Mode::Apply }, &who, input, Asks::Secret(ask)).await
    }

    async fn turn(&self, mode: Mode, who: &Actor, input: Input, asks: Asks<'_>) -> Reply {
        if input.tenant.split('/').count() > MAX_TENANT_DEPTH + 1 {
            return bad(&format!("the tenant's path has more than {MAX_TENANT_DEPTH} names below the root"));
        }
        let given = match self.inner.writes.turn(&place(&self.inner.writes, who, &input.tenant), Some(WAITING)).await {
            Ok(t) => t,
            Err(over) => return over.reply(who, "writes waiting"),
        };
        // The token again, inside the turn: one removed while its request waited writes nothing.
        let Some(who) = self.inner.auth.again(who) else { return unknown_token() };
        let vault = self.vault();
        let mut unwritten = None;
        for _ in 0..TRIES {
            let step = self.evaluate(|r, (ms, run)| {
                let at = Turn { mode, given: &given, input: &input, asks, vault, unwritten: unwritten.as_ref(), actor: &who, auth: &self.inner.auth, seed: &self.inner.seed, ms, run, requests: &self.inner.requests };
                evaluate_turn(&at, r, &self.inner.ledger)
            });
            let step = match step.await {
                Ok(Some(Ok(s))) => s,
                Ok(Some(Err(e))) => return ng_authz::fault(&e),
                Ok(None) => continue,
                Err(e) => return store_fault(&e),
            };
            let (proposal, mut reply, values) = match step {
                Step::Answer(r) => return r,
                Step::Commit { proposal, reply, values } => (proposal, reply, values),
            };
            // Before the entry: a kill between the two leaves a value that no entry names.
            if let (Some(made), Some(ask)) = (&values.made, asks.secret())
                && let Err(e) = ask.sealer.seal(made).await
            {
                // Whoever may write the secret reads the answer, and this may name a folder of the
                // control plane's machine.
                eprintln!("ngd: a version of a secret could not be sealed: {e}");
                return fault("the version could not be sealed, and nothing was changed; the control plane's log says why");
            }
            #[cfg(feature = "break-requests")]
            let req = proposal.request.clone();
            let committed = match self.inner.engine.commit(*proposal).await {
                Ok(c) => c,
                Err(e) => {
                    if never_written(&e) {
                        take_back(vault, &values.made);
                    }
                    return if let StoreError::TooLarge = e { one_refusal("P0603", "", "its entry would be larger than one may be: write it in parts".into()) } else { store_fault(&e) };
                }
            };
            // Every verdict but `Applied` is of an entry that changed nothing. `Replayed` is too: what
            // the store has is another entry of the same request, with a version of its own.
            if committed.verdict != Verdict::Applied {
                take_back(vault, &values.made);
            }
            match committed.verdict {
                Verdict::Applied => {
                    #[cfg(feature = "break-requests")]
                    self.inner.requests.applied(req, committed.index);
                    if let Json::Object(m) = &mut reply {
                        m.insert("index".into(), json!(ix(committed.index)));
                    }
                    if let Some(made) = &values.made {
                        vault.recorded(made.secret, made.version);
                    }
                    let gone = |(id, n): &(Id, Option<u64>)| vault.remove(*id, *n).err();
                    if let Some(e) = tokio::task::block_in_place(|| values.gone.iter().find_map(gone)) {
                        eprintln!("ngd: a value that is to go is still there, at index {}: {e}", ix(committed.index));
                        return fault(&format!("the store has recorded it at index {}, and a value is still there; the control plane's log says why. The next start tries again", ix(committed.index)));
                    }
                    return (200, reply);
                }
                // The store moved, or a request landed between the read and the commit: evaluate again.
                Verdict::FailedStale | Verdict::Replayed => unwritten = values.made,
                Verdict::FailedRequest => return one_refusal("P0701", "", "the request ID was used for another request".into()),
                Verdict::FailedPrev | Verdict::FailedIdentity | Verdict::FailedName | Verdict::FailedHeld => {
                    return fault(&format!("the store failed the entry at index {}: {:?}", committed.index.0, committed.verdict));
                }
            }
        }
        refusal(503, "S0503", "the store kept moving under the evaluation")
    }
}

/// Whether the store's answer says that an entry is not in the log. After any other error it may be
/// there, and commit yet.
fn never_written(e: &StoreError) -> bool {
    match e {
        StoreError::TooLarge | StoreError::NotLeader { .. } => true,
        StoreError::Unknown | StoreError::NotYet | StoreError::Busy | StoreError::Stopped | StoreError::Engine(_) => false,
    }
}

/// Values whose entry was not written, by the store's own answer, go at once: no version of the
/// store will ever name them. One whose entry has an unknown fate stays, as after a kill.
fn take_back<'m>(vault: &dyn Vault, made: impl IntoIterator<Item = &'m Made>) {
    for made in made {
        if let Err(e) = tokio::task::block_in_place(|| vault.unwritten(made)) {
            eprintln!("ng-admission: a value that no entry names is still there: {e}");
        }
    }
}

/// What one turn evaluates.
struct Turn<'t> {
    mode: Mode,
    /// Its turn in the queue, which it tells of the tenant it finds.
    given: &'t ng_authz::Turn,
    input: &'t Input,
    asks: Asks<'t>,
    vault: &'t dyn Vault,
    /// What it sealed at its last try, whose entry was not written.
    unwritten: Option<&'t Made>,
    actor: &'t Actor,
    auth: &'t Auth,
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

/// Whether an object was in the store at an index. A live person's was theirs then too: an actor
/// that is retired is not brought back, and one added again under its name is another.
fn was_there(c: &Catalog<'_>, id: Id, at: Index) -> Result<bool, String> {
    let mut after = None;
    loop {
        let p = c.reader().history(id, Page { after: after.take(), limit: 0 }).map_err(|e| format!("the store's read failed: {e:?}"))?;
        if p.items.iter().any(|r| r.index <= at) {
            return Ok(true);
        }
        match p.next {
            Some(n) => after = Some(n),
            None => return Ok(false),
        }
    }
}

/// A plan as it is answered.
fn plan_of(ev: &Evaluation, rejections: Vec<Json>, at: Index, diff_hash: &str) -> Json {
    let plan = json!({"read_at": ix(at), "objects": ev.plan_objects, "references": ev.references, "rejections": rejections, "diff_hash": diff_hash});
    told(plan, ev)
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
    let may = match t.asks {
        Asks::SignIn(_) => sight.may_sign_in(t.actor),
        Asks::Changeset | Asks::Secret(_) => sight.may_write(&input.tenant),
    };
    if let Err(reply) = may {
        return Ok(Step::Answer(reply));
    }
    let tenant = match hidden_err(c.tenant_id(&input.tenant))? {
        Ok(t) => t,
        Err(reply) => return Ok(Step::Answer(reply)),
    };
    t.given.found(&input.tenant);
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
    if input.removes.is_some() && !(t.actor.line() == "root" && sight.root_admin(&c)) {
        return Ok(Step::Answer(refusal(403, "A0101", "the cluster's own operations need admin on the root through a root token")));
    }

    // A request ID seen before: the same request is answered as it was, another refused.
    let mut request = None;
    if mode != Mode::Plan
        && let Some(rid) = &input.request_id
    {
        let Some(id) = parse_id(rid) else { return Ok(Step::Answer(bad(&format!("request_id {rid:?} is not an identity")))) };
        let want = match t.asks {
            Asks::Changeset => content(mode, input),
            Asks::Secret(ask) => Hash(ask.content),
            Asks::SignIn(ask) => ask.content(),
        };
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
    let with_request = |reply: &Json| request.map(|(id, content)| Request { actor, id, content, reply: reply.to_string().into_bytes() });
    // The root has no write budget, so nothing is charged for either.
    if let Asks::SignIn(ask) = t.asks {
        let mut ids = Fresh { ms: t.ms };
        let mut next = match signin::next(&c, t.auth, t.actor, ask, t.ms, &mut ids)? {
            Ok(next) => next,
            Err(refused) => return Ok(Step::Answer(refused)),
        };
        if mode == Mode::Plan {
            if let Json::Object(m) = &mut next.reply {
                m.remove("id");
            }
            return Ok(Step::Answer((200, next.reply)));
        }
        let proposal = Proposal {
            base: Some(point.change),
            generation: Gen(1),
            tenant,
            actor: writer,
            body: Body::Decision { id: ids.fresh(), target: None, reason: next.reason.into(), read_at: point.index, reads: Vec::new(), declared: 0 },
            request: with_request(&next.reply),
            rows: vec![next.row],
            refs: next.refs,
        };
        return Ok(Step::Commit { proposal: Box::new(proposal), reply: next.reply, values: secrets::After::default() });
    }

    // An approval stands for its changeset: evaluated again now, it must make the same diff. One
    // made for a named person is applied by that person only, and each is applied once: the entry
    // that applies it retires it.
    let mut approved = None;
    let planned = t.asks.secret().map(|ask| secrets::plan(&c, t.vault, tenant, ask, t.actor, t.ms, t.unwritten)).transpose()?;
    let cs_json = match (&input.approval, &input.changeset, mode, &planned) {
        (_, _, _, Some(p)) => p.changeset.clone(),
        (Some(a), None, Mode::Apply, None) => {
            let ap = parse_id(a).map(|id| c.get(id)).transpose()?.flatten();
            let apk = c.kind_row(c.root, "approval")?.ok_or("there is no approval kind")?;
            let ap = ap.filter(|row| row.kind == apk.id && row.tenant == tenant);
            let Some(ap) = ap else {
                return Ok(Step::Answer(one_refusal("P0703", "", format!("there is no approval {a} in this tenant"))));
            };
            let def = c.def(&apk)?;
            let (Some(input_text), Some(diff)) = (text_of(&def, &ap, "input"), text_of(&def, &ap, "diff")) else {
                return Err("an approval without its input".into());
            };
            // Whom it is for, by identity: the person of that name when it was made, or its
            // approver when it names nobody. A name nobody had then is not refused when the
            // approval is made, since that would tell a tenant who has a token.
            let named = text_of(&def, &ap, "for").filter(|f| !f.is_empty());
            let theirs = match &named {
                Some(n) => n == t.actor.person() && was_there(&c, writer, ap.index)?,
                None => ap.writer == writer,
            };
            if !theirs {
                let whom = named.map_or("the person who made it".into(), |n| format!("{n} as enrolled when it was made"));
                return Ok(Step::Answer(one_refusal("P0704", &id_text(ap.id), format!("the approval is for {whom}, and only they may apply it"))));
            }
            // It counts only while whoever gave it, a person or their agent, may still approve
            // here (ADR 0022). It is theirs to apply, so they are told, and not who gave it.
            let agent = match text_of(&def, &ap, "agent_id").filter(|a| !a.is_empty()) {
                Some(a) => Some(parse_id(&a).ok_or("an approval's agent is not an identity")?),
                None => None,
            };
            if !ng_authz::may_approve(&c, t.auth, ap.writer, agent, tenant)? {
                let msg = format!("the approval {} does not count: who gave it no longer holds a role that allows approve in this tenant", id_text(ap.id));
                return Ok(Step::Answer(refusal(403, "A0101", &msg)));
            }
            if ap.state != State::Live {
                return Ok(Step::Answer(one_refusal("P0702", "", format!("the approval {} was applied, and an approval is applied once", id_text(ap.id)))));
            }
            approved = Some((diff, ap));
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
    let node = match (&input.removes, c.kind_row(c.root, nodes::KIND)?) {
        (Some(name), Some(kind)) => c.find(c.root, kind.id, name)?,
        (_, _) => None,
    };
    let ends = match node.as_ref().map(|n| nodes::ends(&c, n)).transpose()? {
        Some(Ok(ends)) => Some(ends),
        Some(Err(reply)) => return Ok(Step::Answer(reply)),
        None => None,
    };
    let who = Who { actor: writer, sight: &sight, release, secret: planned.as_ref(), vault: t.vault, older: approved.is_none() && mode != Mode::Approve, removes: node.map(|n| n.id) };
    let ev: Evaluation = eval::evaluate(&c, seed, tenant, &who, &ledger, &cs, &mut ids)?;
    let diff_hash = canon::hash_text(&ev.diff);
    if let (Mode::Plan, Some(ends), true) = (mode, &ends, ev.rejections.is_empty()) {
        let mut reply = ends.reply.clone();
        reply["index"] = json!(ix(point.index));
        return Ok(Step::Answer((200, reply)));
    }
    if mode == Mode::Plan && input.removes.is_none() {
        let rejections: Vec<Json> = ev.rejections.iter().map(eval::Rejection::json).collect();
        let plan = plan_of(&ev, rejections, point.index, &diff_hash);
        return Ok(Step::Answer((200, if let Some(p) = planned { p.answer(plan) } else { plan })));
    }
    if !ev.rejections.is_empty() {
        return Ok(Step::Answer(refused(&ev.rejections)));
    }
    if let Some((want, _)) = &approved
        && *want != diff_hash
    {
        return Ok(Step::Answer(one_refusal("P0702", "", "the changeset no longer makes the diff that was approved".into())));
    }
    // Rejections aside, an answer to a change of a secret holds its plan.
    let answered = planned.as_ref().map(|p| p.answer(plan_of(&ev, Vec::new(), point.index, &diff_hash)));
    if mode == Mode::Apply && ev.unchanged() {
        let reply = match answered {
            Some(mut reply) => {
                reply["index"] = json!(ix(point.index));
                return Ok(Step::Answer((200, reply)));
            }
            None => json!({"index": ix(point.index), "objects": [], "outcomes": 0, "unchanged": true}),
        };
        return Ok(Step::Answer((200, told(reply, &ev))));
    }

    // The write budget, at the turn's running time: a refusable write is refused while the
    // changes level is spent, one never refused for that while the allowance is.
    if actor != release
        && let Some(h) = ledger.nearest(tenant)
        && let Some(b) = ledger.get(h)
    {
        let wb = budget_field(&c)?;
        let keys: Vec<Vec<ng_model::FieldId>> = ev.rows.iter().map(|r| r.set.keys().copied().collect()).collect();
        let seen: Vec<Seen<'_>> = ev.rows.iter().zip(&keys).map(|(r, k)| Seen { op: r.op, id: r.id, kind: r.kind, fields: k }).collect();
        let always = mode == Mode::Apply && ev.refs.is_empty() && always_admitted(tenant, c.tenant_kind, wb, &seen);
        if always && b.allowance.at(t.run) <= 0 {
            return Ok(Step::Answer(spent(&c, &sight, h, "Q0104", "has spent its allowance", b.allowance, t.run)?));
        }
        if !always && b.changes.at(t.run) <= 0 {
            return Ok(Step::Answer(spent(&c, &sight, h, "Q0102", "is spent", b.changes, t.run)?));
        }
    }
    drop(ledger);

    match mode {
        Mode::Approve => {
            let apk = c.kind_row(c.root, "approval")?.ok_or("there is no approval kind")?;
            let def = c.def(&apk)?;
            let id = ids.fresh();
            let set = insert_fields(
                &def,
                &[
                    ("input", Value::Str(cs_json.to_string())),
                    ("diff", Value::Str(diff_hash.clone())),
                    ("proposer", Value::Str(id_text(writer))),
                    ("for", Value::Str(input.for_person.clone().unwrap_or_default())),
                    ("agent", Value::Str(t.actor.agent().unwrap_or_default().to_owned())),
                    ("agent_id", Value::Str(agent.map(id_text).unwrap_or_default())),
                ],
            );
            let reply = warned(json!({"approval": id_text(id), "diff_hash": diff_hash}), &ev.warnings);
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
                body: Body::Decision { id, target: None, reason: "approval".into(), read_at: point.index, reads: Vec::new(), declared: 0 },
                request: with_request(&reply),
                rows: vec![row],
                refs: Vec::new(),
            };
            Ok(Step::Commit { proposal: Box::new(proposal), reply, values: secrets::After::default() })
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
            let (ended, removed) = ends.map(|e| (e.rows, e.reply)).unzip();
            let reply = answered.or(removed).unwrap_or_else(|| told(Json::Object(m), &ev));
            let secret = c.kind_row(c.root, secrets::KIND)?.ok_or("there is no secret kind")?.id;
            let mut values = planned.map_or_else(secrets::After::default, |p| p.after(tenant, &ev.rows, secret));
            values.gone.extend(ev.rows.iter().filter(|r| r.kind == secret && r.op == Op::Tombstone).map(|r| (r.id, None)));
            let mut rows = ev.rows;
            rows.extend(approved.map(|(_, ap)| tombstone(&ap, ap.writer)));
            rows.extend(ended.into_iter().flatten());
            let proposal = Proposal {
                base: Some(point.change),
                generation: Gen(1),
                tenant,
                actor: writer,
                body: Body::Changeset { id: cs_id, agent, diff: ev.diff, changes: ev.changes },
                request: with_request(&reply),
                rows,
                refs: ev.refs,
            };
            Ok(Step::Commit { proposal: Box::new(proposal), reply, values })
        }
        Mode::Plan => Err("a plan is not committed".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A write takes its turn from the tenant it names only when its token's lines may let it
    /// write there, and from one that is there; every other takes it from its own tenant.
    #[tokio::test]
    async fn a_write_waits_where_its_token_may_write() {
        let dir = std::env::temp_dir().join(format!("ng-admission-place-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("a folder");
        let file = dir.join("tokens");
        let add = |person: &str, role: &str, tenant: &str, agent| ng_authz::add_token(&file, person, role, tenant, "never", agent).expect("a token");
        let (ann, eve) = (add("ann", "admin", "root/a", None), add("eve", "reader", "root/a", None));
        let bot = add("ann", "admin", "root", Some("bot"));
        let auth = Auth::open(&file).expect("the token file");
        let writes = Queue::new(1, 1);
        let at = |token: &str, tenant: &str| place(&writes, &auth.check(token).expect("an actor"), tenant).path;

        assert_eq!(at(&ann, "root/a/x/y"), "root/a", "a tenant nobody has found");
        writes.turn(&own("test"), None).await.expect("a turn").found("root/a/x");
        writes.turn(&own("test"), None).await.expect("a turn").found("root/b");
        assert_eq!(at(&ann, "root/a/x/y"), "root/a/x");
        for elsewhere in ["root/b", "root", "root/ab", "", "root/a/../b"] {
            assert_eq!(at(&ann, elsewhere), "root/a", "{elsewhere:?}");
        }
        assert_eq!(at(&eve, "root/a/x"), "root/a", "it only reads there");
        assert_eq!(at(&bot, "root/a/x"), "root/a/x");
        assert_eq!(at(&bot, "root/b"), "root", "its person writes nothing there");
        let actor = |token: &str| place(&writes, &auth.check(token).expect("an actor"), "root/a").actor;
        assert_ne!(actor(&ann), actor(&bot), "an agent waits as itself");
        std::fs::remove_dir_all(&dir).expect("removed");
    }
}
