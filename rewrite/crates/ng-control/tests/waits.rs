//! The runtime held to its rules by a controller of the test's own, over the store in memory: each
//! wait ends by its own cause and by no other, no cause is lost between what a controller read and
//! its wait, and what it does not declare fails it.

use ng_admission::Admission;
use ng_authz::{Auth, Catalog, add_token};
use ng_control::{Answer, Asked, Clock, Clocks, Control, Controller, Decision, DecisionRow, NodeForm, Now, Says, Side, Suppose, Until, View, Watched, id_text};
use ng_kinds::{Seed, parse_seed};
use ng_memstore::MemStore;
use ng_model::{Budget, Caller, Committed, Gen, Id, Index, Page, Proposal, Row};
use ng_nodeproto::bounded::Bytes;
use ng_nodeproto::v1::{Answers, End, ExecId, ExecState, Exit, MemoryUse, Phase, PortState, Readiness, Report, SessionNo};
use ng_storeapi::{Reader, Store, StoreError};
use serde_json::{Map, Value as Json, json};
use std::collections::{BTreeMap, VecDeque};
use std::num::NonZeroU16;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering::SeqCst};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::sync::Notify;

const MIB: u64 = 1 << 20;

type Rule = Box<dyn FnOnce(&View<'_>, Now) -> Answer + Send>;
type Fault = fn(&View<'_>, Now) -> Answer;

/// What the test's controller answers for each object, one for each time it is asked and then
/// nothing, and how often it was asked.
#[derive(Default)]
struct Script {
    rules: BTreeMap<String, VecDeque<Rule>>,
    asked: BTreeMap<String, u32>,
}

struct Probe(Arc<Mutex<Script>>);

impl Controller for Probe {
    fn name(&self) -> &'static str {
        "probe"
    }

    fn decide(&self, v: &View<'_>, now: Now) -> Answer {
        let name = &v.object().name;
        let rule = {
            let mut s = self.0.lock().expect("the script");
            *s.asked.entry(name.clone()).or_default() += 1;
            s.rules.get_mut(name).and_then(VecDeque::pop_front)
        };
        rule.map_or(Answer::Nothing { why: "nothing is left to do".into() }, |rule| rule(v, now))
    }
}

/// The store in memory, with what a real one may do.
#[derive(Default)]
struct Real {
    inner: Arc<MemStore>,
    /// Once this is set, the next commit takes a while, and tells that it began. As a member's, it
    /// goes on when nobody waits for it.
    slow: AtomicBool,
    begun: Notify,
    /// Once this is set, the first read after one of an older index fails.
    fails: AtomicBool,
    failing: AtomicBool,
}

impl Store for Real {
    type Reader = <MemStore as Store>::Reader;

    async fn commit(&self, p: Proposal) -> Result<Committed, StoreError> {
        let (inner, slow) = (Arc::clone(&self.inner), self.slow.swap(false, SeqCst));
        let done = tokio::spawn(async move {
            if slow {
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
            inner.commit(p).await
        });
        if slow {
            self.begun.notify_one();
        }
        done.await.expect("the commit")
    }

    async fn read_latest(&self, b: Budget) -> Result<Self::Reader, StoreError> {
        if self.failing.swap(false, SeqCst) {
            return Err(StoreError::Busy);
        }
        self.inner.read_latest(b).await
    }

    async fn read_at(&self, at: Index, b: Budget) -> Result<Self::Reader, StoreError> {
        self.failing.store(self.fails.swap(false, SeqCst), SeqCst);
        self.inner.read_at(at, b).await
    }

    fn now(&self) -> (i64, i64) {
        self.inner.now()
    }

    fn term(&self) -> Result<u64, StoreError> {
        self.inner.term()
    }
}

/// A store with a node in it, and the runtime with the test's controller, not running yet.
#[derive(Clone)]
struct Rig {
    real: Arc<Real>,
    store: Arc<Watched<Real>>,
    admission: Admission,
    tokens: PathBuf,
    token: String,
    control: Control,
    script: Arc<Mutex<Script>>,
}

fn fields(j: Json) -> Map<String, Json> {
    let Json::Object(m) = j else { panic!("fields are an object") };
    m
}

fn put(kind: &str, name: &str, fields: Json) -> Json {
    json!({"op": "put", "kind": kind, "name": name, "fields": fields})
}

/// `more` is the declaration, but for its name and its budget.
async fn rig(name: &str, more: Json) -> Rig {
    rig_by(name, more, Clocks::default()).await
}

fn declared(more: Json) -> Json {
    let mut declaration = json!({"name": "probe", "runs": "runtime", "writes": ["volume_node"], "budget": 20, "refill_ms": 30000});
    declaration.as_object_mut().expect("an object").extend(fields(more));
    declaration
}

fn seed_with(release: u32, declaration: &Json) -> Seed {
    let mut seed: Json = serde_json::from_str(include_str!("../../../seed/kinds.json")).expect("the seed is JSON");
    seed["cluster_version"] = release.into();
    seed["controllers"].as_array_mut().expect("controllers").push(declaration.clone());
    parse_seed(&seed.to_string()).unwrap_or_else(|e| panic!("{e}"))
}

async fn rig_by(name: &str, more: Json, clocks: Clocks) -> Rig {
    let seed = seed_with(1, &declared(more));
    let folder = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join(format!("waits-{name}-{}", std::process::id()));
    std::fs::create_dir_all(&folder).expect("a folder for the tokens");
    let file = folder.join("tokens");
    let token = add_token(&file, "ann", "admin", "root", "never", None).expect("a token");
    let auth = Arc::new(Auth::open(&file).expect("the token file"));
    let real = Arc::new(Real::default());
    let store = Arc::new(Watched::new(Arc::clone(&real)));
    let admission = Admission::open_with(Arc::clone(&store), auth, seed).await.expect("admission");
    let script = Arc::new(Mutex::new(Script::default()));
    let probe: Vec<Box<dyn Controller>> = vec![Box::new(Probe(Arc::clone(&script)))];
    let control = Control::new(Arc::clone(&store), admission.clone(), probe, clocks).await.expect("the runtime");
    let r = Rig { real, store, admission, tokens: file, token, control, script };
    r.apply(json!([put("node", "one", json!({"actor": "one"}))])).await;
    r.offers(1024 * MIB).await;
    r
}

impl Rig {
    async fn apply(&self, changes: Json) {
        let body = json!({"tenant": "root", "changeset": {"changes": changes}}).to_string();
        let (status, answer) = self.admission.apply(&self.token, body.as_bytes()).await;
        assert_eq!(status, 200, "{body}: {answer}");
    }

    async fn volumes(&self, names: &[&str]) {
        let volume = |name: &&str| put("volume", name, json!({"class": "pinned", "size": "1Gi"}));
        self.apply(names.iter().map(volume).collect()).await;
    }

    async fn rows(&self, kind: &str) -> Vec<Row> {
        let r = self.store.read_latest(Budget { caller: Caller::System, millis: 10_000 }).await.expect("a reader");
        let c = Catalog::open(&r).expect("the catalog");
        let k = c.kind_row(c.root, kind).expect("a read").expect("the kind");
        r.list(c.root, k.id, Page { after: None, limit: 1000 }).expect("a list").items
    }

    async fn row(&self, kind: &str, name: &str) -> Row {
        self.rows(kind).await.into_iter().find(|row| row.name == name).unwrap_or_else(|| panic!("there is no {kind} {name}"))
    }

    /// The node says that it has this much memory to give, all of which it may be given, and that
    /// its volume group is empty.
    async fn offers(&self, offered: u64) {
        let given = fields(json!({"memory": {"offered": offered, "kept": 512 * MIB}, "group": {"used": 0, "free": 100 * 1024 * MIB}}));
        let row = match self.rows("node_facts").await.pop() {
            Some(f) => DecisionRow::Update { id: f.id, prev: f.rev, fields: given },
            None => {
                let mut all = fields(json!({"node": "one", "arch": "arm64", "kernel": "k", "runtime": "r", "cpus": 4, "classes": ["sandbox"], "disk": {"used": 0, "free": 1}}));
                all.extend(given);
                DecisionRow::Insert { id: self.control.fresh().expect("an identity"), kind: "node_facts".into(), name: "one".into(), about: None, fields: all }
            }
        };
        let at = self.control.read(|look| Ok(look.point)).await.expect("a read");
        let d = Decision { reason: "a test".into(), reads: Vec::new(), rows: vec![row] };
        self.control.decide("sessions", at, d).await.expect("the node's facts");
    }

    /// What the controller answers for an object the next times it is asked.
    fn answers(&self, object: &str, rules: Vec<Rule>) {
        self.script.lock().expect("the script").rules.insert(object.into(), rules.into());
    }

    /// How often it was asked about each object, once nothing has moved for a while.
    async fn asked(&self) -> BTreeMap<String, u32> {
        let counts = || self.script.lock().expect("the script").asked.clone();
        let mut before = counts();
        loop {
            tokio::time::sleep(Duration::from_millis(250)).await;
            let now = counts();
            if now == before {
                return now;
            }
            before = now;
        }
    }

    /// Nothing but this moved the counts, by one each.
    async fn asks(&self, cause: &str, before: &mut BTreeMap<String, u32>, objects: &[&str]) {
        let now = self.asked().await;
        let more: BTreeMap<_, _> = now.iter().filter(|(name, n)| before.get(*name) != Some(n)).map(|(name, n)| (name.as_str(), n - before.get(name).unwrap_or(&0))).collect();
        assert_eq!(more, objects.iter().map(|name| (*name, 1)).collect(), "{cause}");
        *before = now;
    }

    /// What a controller says of an object, now or if this were so.
    async fn says(&self, controller: &str, object: Id, suppose: Option<Suppose>) -> Asked {
        let side = if suppose.is_some() { Side::Then } else { Side::Now };
        self.control.inquire(object, suppose, |q| q.asked(object, side)).await.expect("an answer").into_iter().find(|a| a.controller == controller).expect("the controller")
    }

    fn hears(&self, node: Id, executions: Vec<ExecState>) {
        let report = Report { session: SESSION, seq: 1, applied: None, executions, volumes: Vec::new(), gateways: Vec::new(), signed_out: Vec::new(), facts: None };
        self.control.heard(node, report);
    }

    /// Does something from within a controller, as another task would beside it.
    fn meanwhile(&self, f: impl Future<Output = ()>) {
        tokio::task::block_in_place(|| tokio::runtime::Handle::current().block_on(f));
    }
}

const SESSION: SessionNo = SessionNo { generation: Gen(1), term: 1, count: 1 };

fn wait(until: Until) -> Rule {
    Box::new(|_, _| Answer::Wait { until: vec![until], why: "a test".into() })
}

fn write(v: &View<'_>) -> Answer {
    let row = DecisionRow::Insert {
        id: v.fresh(0),
        kind: "volume_node".into(),
        name: v.object().name.clone(),
        about: None,
        fields: fields(json!({"volume": v.object().name, "node": "one"})),
    };
    Answer::Write(Decision { reason: "a test".into(), reads: Vec::new(), rows: vec![row] })
}

fn volumes() -> Json {
    json!({"acts_on": ["volume"], "checks": [{"system": "door", "period_ms": 1000}], "reads": [{"kind": "volume", "field": "backup_keep", "path": "self"}]})
}

/// The slice's claim. Each cause asks about the one object that waits for it, once, and what comes
/// near it asks about none.
#[tokio::test(flavor = "multi_thread")]
async fn each_wait_ends_by_its_own_cause_and_by_no_other() {
    let r = rig("causes", volumes()).await;
    r.volumes(&["time", "node", "applied", "row", "room", "none"]).await;
    r.apply(json!([put("workload", "w", json!({"image": "a.example/w:1"})), put("workload", "x", json!({"image": "a.example/x:1"}))])).await;
    let (one, w) = (r.row("node", "one").await.id, r.row("workload", "w").await.id);
    let hour = r.control.wall() + 3_600_000;
    let room = || Until::Room { memory: 2048 * MIB, volumes: 0 };
    r.answers("time", vec![wait(Until::Time { at: hour, clock: Clock::Wall })]);
    r.answers("node", vec![wait(Until::Node(one)), wait(Until::Node(one))]);
    r.answers("applied", vec![wait(Until::Applied { node: one, at: Index(1000) })]);
    r.answers("row", vec![wait(Until::Row(w))]);
    r.answers("room", vec![wait(room()), wait(room())]);
    tokio::spawn(r.control.clone().run());
    let mut n = BTreeMap::new();
    r.asks("the start", &mut n, &["applied", "node", "none", "room", "row", "time"]).await;

    r.hears(one, Vec::new());
    r.asks("the node is heard", &mut n, &["node"]).await;
    r.hears(one, Vec::new());
    r.asks("it is heard again", &mut n, &[]).await;
    r.control.matches(one, SESSION, Index(999));
    r.asks("an older set is applied", &mut n, &[]).await;
    r.control.matches(one, SESSION, Index(1000));
    r.asks("the set is applied", &mut n, &["applied"]).await;
    r.apply(json!([put("workload", "x", json!({"image": "a.example/x:2"}))])).await;
    r.asks("another row changes", &mut n, &[]).await;
    r.apply(json!([put("workload", "w", json!({"image": "a.example/w:2"}))])).await;
    r.asks("the row changes", &mut n, &["row"]).await;
    r.offers(2047 * MIB).await;
    r.asks("a node has more room, and not enough", &mut n, &[]).await;
    r.offers(2048 * MIB).await;
    r.asks("a node has the room", &mut n, &["room"]).await;
    r.offers(4096 * MIB).await;
    r.asks("a node that had it has more", &mut n, &[]).await;
    r.control.gone(one, SESSION);
    r.asks("the node is silent", &mut n, &["node"]).await;

    // What it declares that it reads asks at any time, and what it does not asks at none.
    r.apply(json!([put("volume", "none", json!({"class": "pinned", "size": "1Gi", "backup": "off"}))])).await;
    r.asks("a field it does not read", &mut n, &[]).await;
    r.apply(json!([put("volume", "time", json!({"class": "pinned", "size": "1Gi", "backup_keep": 3}))])).await;
    r.asks("a field it reads", &mut n, &["time"]).await;
    let id = r.row("volume", "none").await.id;
    r.control.checked("door", id, json!("open"));
    r.asks("a check it declares", &mut n, &["none"]).await;
    r.control.checked("door", id, json!("open"));
    r.asks("the same again", &mut n, &[]).await;
    r.control.checked("window", id, json!("open"));
    r.asks("a check it does not declare", &mut n, &[]).await;
}

/// A cause may come while the controller is asked, after what it was given was read. Each is still
/// to be followed when its wait is kept, or its answer is that there is nothing to do.
#[tokio::test(flavor = "multi_thread")]
async fn a_cause_between_the_read_and_the_wait_is_not_lost() {
    let r = rig("race", volumes()).await;
    let all = ["applied", "check", "itself", "node", "room", "row", "time"];
    r.volumes(&all).await;
    r.apply(json!([put("workload", "w", json!({"image": "a.example/w:1"}))])).await;
    let (one, w, check) = (r.row("node", "one").await.id, r.row("workload", "w").await.id, r.row("volume", "check").await.id);
    let r1 = r.clone();
    let rule = move |cause: Box<dyn FnOnce(&Rig) + Send>, answer: Answer| -> Vec<Rule> {
        let r = r1.clone();
        vec![Box::new(move |_, _| {
            cause(&r);
            answer
        })]
    };
    let waits = |until| Answer::Wait { until: vec![until], why: "a test".into() };
    let two = Id([2; 16]);
    r.answers("node", rule(Box::new(move |r| r.hears(two, Vec::new())), waits(Until::Node(two))));
    let applied = move |r: &Rig| {
        r.hears(one, Vec::new());
        r.control.matches(one, SESSION, Index(1000));
    };
    r.answers("applied", rule(Box::new(applied), waits(Until::Applied { node: one, at: Index(1000) })));
    let changed = |r: &Rig| r.meanwhile(r.apply(json!([put("workload", "w", json!({"image": "a.example/w:2"}))])));
    r.answers("row", rule(Box::new(changed), waits(Until::Row(w))));
    let room = |r: &Rig| r.meanwhile(r.offers(2048 * MIB));
    r.answers("room", rule(Box::new(room), waits(Until::Room { memory: 2048 * MIB, volumes: 0 })));
    let itself = |r: &Rig| r.meanwhile(r.apply(json!([put("volume", "itself", json!({"class": "pinned", "size": "1Gi", "backup_keep": 3}))])));
    r.answers("itself", rule(Box::new(itself), Answer::Nothing { why: "a test".into() }));
    r.answers("check", rule(Box::new(move |r| r.control.checked("door", check, json!("open"))), Answer::Nothing { why: "a test".into() }));
    let late: Rule = Box::new(|_, now| {
        std::thread::sleep(Duration::from_millis(20));
        Answer::Wait { until: vec![Until::Time { at: now.running + 10, clock: Clock::Running }], why: "a test".into() }
    });
    r.answers("time", vec![late]);

    tokio::spawn(r.control.clone().run());
    assert_eq!(r.asked().await, all.iter().map(|name| ((*name).to_owned(), 2)).collect());
}

/// A client may close its connection while its change is written. The change is applied all the
/// same, later, and asks as any other does.
#[tokio::test(flavor = "multi_thread")]
async fn a_change_whose_client_left_asks() {
    let r = rig("left", volumes()).await;
    tokio::spawn(r.control.clone().run());
    let mut n = BTreeMap::new();
    r.asks("the start", &mut n, &[]).await;
    r.real.slow.store(true, SeqCst);
    tokio::select! {
        () = r.volumes(&["a"]) => panic!("it was answered before the client left"),
        () = r.real.begun.notified() => {}
    }
    r.asks("the change is applied", &mut n, &["a"]).await;
}

/// A step may fail after it read what a changed row referred to before. What it had read is
/// followed by the next, though nothing else comes.
#[tokio::test(flavor = "multi_thread")]
async fn a_step_that_fails_loses_nothing() {
    let r = rig("fails", json!({"acts_on": ["volume"], "reads": [{"kind": "workload", "path": "targets"}]})).await;
    r.volumes(&["disk"]).await;
    let mounts = |mounts: Json| put("workload", "w", json!({"image": "a.example/w:1", "mounts": mounts}));
    r.apply(json!([mounts(json!([{"volume": "disk", "path": "/d"}]))])).await;
    tokio::spawn(r.control.clone().run());
    let mut n = BTreeMap::new();
    r.asks("the start", &mut n, &["disk"]).await;
    r.real.fails.store(true, SeqCst);
    r.apply(json!([mounts(json!([]))])).await;
    tokio::time::sleep(Duration::from_millis(1500)).await;
    assert!(!r.real.fails.load(SeqCst) && !r.real.failing.load(SeqCst), "no read failed");
    r.asks("the volume is mounted no longer", &mut n, &["disk"]).await;
}

/// A controller whose own writes lead back to it writes without end. Its budget holds it, and a
/// restart forgets no hold.
#[tokio::test(flavor = "multi_thread")]
async fn a_loop_is_held_by_its_budget_over_a_restart() {
    let more = json!({"acts_on": ["volume"], "budget": 3, "refill_ms": 3000, "reads": [{"kind": "volume_node", "field": "contents", "path": "field:volume", "own": "yes"}]});
    let r = rig("loop", more).await;
    r.volumes(&["a"]).await;
    let turn: fn(&View<'_>, Now) -> Answer = |v, _| {
        let Some(n) = v.its("volume_node").next() else { return write(v) };
        let other = if n.text("contents") == "new" { "existing" } else { "new" };
        let row = DecisionRow::Update { id: n.id, prev: n.rev, fields: fields(json!({"contents": other})) };
        Answer::Write(Decision { reason: "round and round".into(), reads: Vec::new(), rows: vec![row] })
    };
    let turns = || (0..100).map(|_| Box::new(turn) as Rule).collect();
    r.answers("a", turns());
    let running = tokio::spawn(r.control.clone().run());
    r.asked().await;
    let a = r.row("volume", "a").await.id;
    let figures = async |c: &Control| c.standing().await.expect("the figures").controllers.into_iter().find(|s| s.name == "probe").expect("the controller");
    let held = async |r: &Rig| match r.says("probe", a, None).await.says {
        Says::Held { until, budget: 3, refill_ms: 3000, decision } if decision.reason == "round and round" => until,
        says @ (Says::Answer(_) | Says::Held { .. } | Says::Failed(_) | Says::NotBuilt) => panic!("{says:?}"),
    };
    let s = figures(&r.control).await;
    assert_eq!((s.written, s.held, s.waiting), (3, 1, 1), "{s:?}");
    let until = held(&r).await;
    running.abort();

    let script = Arc::clone(&r.script);
    let again = Control::new(Arc::clone(&r.store), r.admission.clone(), vec![Box::new(Probe(script))], Clocks::default()).await.expect("the runtime");
    let again = Rig { control: again, ..r.clone() };
    tokio::spawn(again.control.clone().run());
    again.asked().await;
    assert!((held(&again).await - until).abs() < 100, "another end of the hold");
    assert_eq!(figures(&again.control).await.written, 0);
    tokio::time::sleep(Duration::from_millis(3000)).await;
    assert_eq!(figures(&again.control).await.written, 1);
}

/// What an audit finds to write is a cause that asked nothing. It is written, and counted.
#[tokio::test(flavor = "multi_thread")]
async fn an_audit_finds_what_was_missed() {
    let r = rig_by("audit", volumes(), Clocks { audit_every: Duration::from_millis(700), ..Clocks::default() }).await;
    r.volumes(&["a", "b"]).await;
    // Asked again by nothing but the audit, it has something to write.
    r.answers("a", vec![Box::new(|_, _| Answer::Nothing { why: "a test".into() }), Box::new(|v, _| write(v))]);
    tokio::spawn(r.control.clone().run());
    tokio::time::sleep(Duration::from_millis(2500)).await;
    let s = r.control.standing().await.expect("the figures");
    let probe = s.controllers.iter().find(|c| c.name == "probe").expect("the controller");
    assert_eq!((probe.asked, probe.written, probe.missed), (2, 1, 1), "{s:?}");
    assert!(s.audits >= 2 && s.stopped.is_none(), "{s:?}");
    assert_eq!(r.rows("volume_node").await.len(), 1);
}

/// A change that cannot be followed stops every controller, and that is told: here a later release
/// declares a path that this one does not know.
#[tokio::test(flavor = "multi_thread")]
async fn a_feed_that_stops_is_told() {
    let r = rig("stops", volumes()).await;
    tokio::spawn(r.control.clone().run());
    r.asked().await;
    let mut later = declared(volumes());
    later["reads"] = json!([{"kind": "volume", "path": "fn:routes"}]);
    let before = r.control.read(|look| Ok(look.point)).await.expect("a read");
    let auth = Arc::new(Auth::open(&r.tokens).expect("the token file"));
    Admission::open_with(Arc::clone(&r.store), auth, seed_with(2, &later)).await.expect("the later release");
    tokio::time::sleep(Duration::from_secs(5)).await;
    assert!(r.control.standing().await.expect("the figures").stopped.is_none(), "it may pass");
    tokio::time::sleep(Duration::from_secs(7)).await;
    let s = r.control.standing().await.expect("the figures").stopped.expect("it has stopped");
    assert!(s.at == Some(Index(before.0 + 1)) && s.for_ms >= 10_000 && s.error.contains("does not follow"), "{s:?}");
}

/// What a controller does not declare fails its invocation, as a fault in its code does. It writes
/// nothing, it is told, and it is asked again later and not at once.
#[tokio::test(flavor = "multi_thread")]
async fn what_is_not_declared_writes_nothing() {
    let r = rig("undeclared", volumes()).await;
    let faults: [(&str, &str, Fault); 9] = [
        ("field", "volume.class", |v, _| {
            assert!(v.object().value("class").is_null() && !v.object().fields().contains_key("class"));
            write(v)
        }),
        ("kind", "the kind workload", |v, _| {
            assert_eq!(v.all("workload").len(), 0);
            write(v)
        }),
        ("nodes", "node.session", |v, _| {
            assert_eq!(v.nodes().count(), 0);
            write(v)
        }),
        ("said", "what nodes say of instances", |v, _| {
            assert!(v.said(v.object().id).is_none());
            write(v)
        }),
        ("system", "the outside system window", |v, _| {
            assert!(v.checked("window").is_none());
            write(v)
        }),
        ("fault", "a fault in its code", |_, _| panic!("a fault of the test's own")),
        ("over", "has come already", |_, now| Answer::Wait { until: vec![Until::Time { at: now.running, clock: Clock::Running }], why: String::new() }),
        ("endless", "names nothing", |_, _| Answer::Wait { until: Vec::new(), why: String::new() }),
        ("refused", "D0102", |v, _| {
            let row = DecisionRow::Insert { id: v.fresh(0), kind: "volume_node".into(), name: "x".into(), about: None, fields: fields(json!({"volume": "another", "node": "one"})) };
            Answer::Write(Decision { reason: "a test".into(), reads: Vec::new(), rows: vec![row] })
        }),
    ];
    r.volumes(&faults.map(|(name, ..)| name)).await;
    r.volumes(&["good"]).await;
    for (name, _, rule) in faults {
        r.answers(name, vec![Box::new(rule)]);
    }
    r.answers("good", vec![Box::new(|v, _| write(v))]);
    tokio::spawn(r.control.clone().run());
    let asked = r.asked().await;
    assert!(asked.values().all(|n| *n == 1), "{asked:?}");
    assert_eq!(r.rows("volume_node").await.iter().map(|row| row.name.as_str()).collect::<Vec<_>>(), ["good"]);
    let figures = || async { r.control.standing().await.expect("the figures").controllers.into_iter().find(|s| s.name == "probe").expect("the controller") };
    let s = figures().await;
    assert_eq!((s.asked, s.written, s.refused, s.waiting), (10, 1, 9, 9), "{s:?}");
    for (name, why, _) in faults {
        let said = r.says("probe", r.row("volume", name).await.id, None).await;
        assert!(matches!(&said.says, Says::Failed(e) if e.contains(why)), "{name}: {said:?}");
    }

    tokio::time::sleep(Duration::from_secs(5)).await;
    let asked = r.asked().await;
    assert_eq!((asked["good"], asked.values().filter(|n| **n > 1).count()), (1, 9), "{asked:?}");
    assert_eq!(figures().await.waiting, 0);
}

/// A changed row leads by the declared path to the objects it concerns, and their views hold it.
#[tokio::test(flavor = "multi_thread")]
async fn a_path_is_followed_whole_and_back() {
    let r = rig(
        "paths",
        json!({"acts_on": ["volume", "workload"], "reads": [
            {"kind": "workload", "path": "targets"},
            {"kind": "volume", "field": "backup_keep", "path": "referrers:workload.mounts"},
            {"kind": "instance", "field": "state", "path": "field:workload/referrers:workload.calls"}]}),
    )
    .await;
    r.volumes(&["disk", "other"]).await;
    let caller = |image: &str, mounts: Json| put("workload", "caller", json!({"image": image, "calls": ["callee"], "mounts": mounts}));
    let mounted = || json!([{"volume": "disk", "path": "/data"}]);
    r.apply(json!([put("workload", "callee", json!({"image": "a.example/b:1"})), caller("a.example/a:1", mounted())])).await;
    let callee = r.row("workload", "callee").await;
    tokio::spawn(r.control.clone().run());
    let mut n = BTreeMap::new();
    r.asks("the start", &mut n, &["callee", "caller", "disk", "other"]).await;

    let saw = Arc::new(Mutex::new(Vec::new()));
    let look = |kind: &'static str, field: &'static str| -> Vec<Rule> {
        let saw = Arc::clone(&saw);
        vec![Box::new(move |v, _| {
            saw.lock().expect("a list").extend(v.all(kind).iter().map(|s| format!("{} {}", s.name, if field.is_empty() { &Json::Null } else { s.value(field) })));
            Answer::Nothing { why: "a test".into() }
        })]
    };
    let seen = || std::mem::take(&mut *saw.lock().expect("a list"));

    r.answers("caller", look("volume", "backup_keep"));
    r.apply(json!([put("volume", "disk", json!({"class": "pinned", "size": "1Gi", "backup_keep": 7}))])).await;
    r.asks("a volume it mounts", &mut n, &["caller"]).await;
    assert_eq!(seen(), ["disk 7"]);

    r.answers("caller", look("instance", "state"));
    let mut given = fields(json!({"workload": "callee", "generation": 1, "placement": "0", "state": "placed", "node": "one", "address": "fd00::1"}));
    let id = r.control.fresh().expect("an identity");
    let rev = r.row("controller", "instances").await.rev;
    let decide = |rows| ng_admission::Decision { controller: "instances".into(), declared: rev, tenant: callee.tenant, target: Some(callee.id), reason: "a test".into(), read_at: Index(1), reads: Vec::new(), rows };
    r.admission.decide(&decide(vec![DecisionRow::Insert { id, kind: "instance".into(), name: "callee/0".into(), about: None, fields: given.clone() }])).await.expect("an instance");
    r.asks("an instance of what it calls", &mut n, &["caller"]).await;
    assert_eq!(seen(), ["callee/0 \"placed\""]);
    given = fields(json!({"address": "fd00::2"}));
    r.admission.decide(&decide(vec![DecisionRow::Update { id, prev: 1, fields: given }])).await.expect("a change of it");
    r.asks("a field it does not read of it", &mut n, &[]).await;

    r.answers("disk", look("workload", ""));
    r.apply(json!([caller("a.example/a:2", json!([{"volume": "disk", "path": "/data"}, {"volume": "other", "path": "/more"}]))])).await;
    r.asks("one more volume is mounted, which is no state of a workload", &mut n, &[]).await;
    r.apply(json!([caller("a.example/a:2", json!([{"volume": "other", "path": "/more"}]))])).await;
    r.asks("a volume is no longer mounted", &mut n, &["disk"]).await;
    assert_eq!(seen(), [""; 0]);
    r.answers("other", look("workload", ""));
    r.apply(json!([{"op": "delete", "kind": "workload", "name": "caller"}])).await;
    r.asks("the workload is deleted, which mounted one and called the other", &mut n, &["callee", "other"]).await;
    assert_eq!(seen(), [""; 0]);
}

/// The runtime's own controllers on the same store: a node that was not heard since the start and
/// one that went silent have two answers, and neither starts anything. What a person supposes is
/// answered and not written.
#[tokio::test(flavor = "multi_thread")]
async fn not_heard_yet_and_silent_are_two_answers() {
    let r = rig("silence", volumes()).await;
    r.apply(json!([put("workload", "w", json!({"image": "a.example/w:1"}))])).await;
    let (one, w) = (r.row("node", "one").await.id, r.row("workload", "w").await.id);
    let start = async || {
        let control = Control::new(Arc::clone(&r.store), r.admission.clone(), ng_control::controllers(), Clocks::default()).await.expect("the runtime");
        Rig { control, ..r.clone() }
    };
    let says = async |r: &Rig, suppose| match r.says("instances", w, suppose).await.says {
        Says::Answer(answer) => format!("{answer:?}"),
        says @ (Says::Held { .. } | Says::Failed(_) | Says::NotBuilt) => panic!("{says:?}"),
    };
    let instance = async || r.rows("instance").await.pop();

    // One that does not run: what it is asked it answers, with the same identities each time.
    let still = start().await;
    still.hears(one, Vec::new());
    let answer = says(&still, None).await;
    assert!(answer.starts_with("Write") && answer.contains("first placement"), "{answer}");
    assert_eq!(answer, says(&still, None).await);

    let first = start().await;
    let running = tokio::spawn(first.control.clone().run());
    first.asked().await;
    assert!(instance().await.is_none(), "nothing is placed on a node that is not heard");
    first.hears(one, Vec::new());
    first.asked().await;
    let placed = instance().await.expect("it is placed");
    assert_eq!(placed.name, format!("w/0-{}", &id_text(w)[28..]));
    running.abort();

    let again = start().await;
    let running = tokio::spawn(again.control.clone().run());
    let answer = says(&again, None).await;
    assert!(answer.starts_with("Wait") && answer.contains("has not been heard yet"), "{answer}");
    let phase = Phase::Running { readiness: Readiness::Ready { for_ms: 1 }, memory: MemoryUse { used: 1, peak: 1, killed: 0 } };
    let exec = ExecState { id: ExecId(Id([9; 16])), instance: placed.id, generation: 1, image: None, for_ms: 1, phase };
    again.hears(one, vec![exec]);
    let answer = says(&again, None).await;
    assert!(answer.starts_with("Nothing"), "{answer}");
    let silent = |answer: &str| answer.starts_with("Wait") && answer.contains("is silent");
    let lost = says(&again, Some(Suppose::Node { node: one, form: NodeForm::Silent })).await;
    assert!(silent(&lost), "{lost}");
    let answer = says(&again, Some(Suppose::Node { node: one, form: NodeForm::Rebooted })).await;
    assert!(answer.starts_with("Write") && answer.contains("lost"), "{answer}");
    again.control.gone(one, SESSION);
    let answer = says(&again, None).await;
    assert!(silent(&answer), "{answer}");
    again.asked().await;
    let after = instance().await.expect("it is there");
    assert_eq!((after.id, after.rev), (placed.id, placed.rev), "nothing was decided about it");
    running.abort();
}

/// The first report of something comes late, and a later one that comes at once dates it 4 s earlier.
/// Whoever waits 5 s from it knows only the date it was asked with. An audit sets each wait anew by
/// what is said then, so the one audit here comes between the two times: it finds a cause that
/// nobody was asked for, unless the date stays.
async fn a_later_report_dates_nothing_earlier(controller: &str, shorter_by: u32, ready: bool) {
    let r = rig(&format!("dates-{controller}"), volumes()).await;
    r.apply(json!([put("workload", "w", json!({"image": "a.example/w:1", "ports": [{"port": 80}]}))])).await;
    let one = r.row("node", "one").await.id;
    let clocks = Clocks { shorter_by, audit_every: Duration::from_millis(2500) };
    let control = Control::new(Arc::clone(&r.store), r.admission.clone(), ng_control::controllers(), clocks).await.expect("the runtime");
    let r = Rig { control, ..r };
    let running = tokio::spawn(r.control.clone().run());
    r.hears(one, Vec::new());
    r.asked().await;
    let instance = r.rows("instance").await.pop().expect("it is placed").id;
    let silent = || Readiness::NotReady { ports: vec![PortState { port: NonZeroU16::new(80).expect("a port"), answers: Answers::Nowhere }] };
    let hears = |exec, for_ms| {
        let readiness = if ready { Readiness::Ready { for_ms } } else { silent() };
        let phase = Phase::Running { readiness, memory: MemoryUse { used: 1, peak: 1, killed: 0 } };
        r.hears(one, vec![ExecState { id: exec, instance, generation: 1, image: None, for_ms, phase }]);
        r.control.matches(one, SESSION, Index(u64::MAX));
    };
    let [before, now] = [8, 9].map(|n| ExecId(Id([n; 16])));
    hears(now, 0);
    // Its node ran it once before, so there is a failure to forget.
    let last_output = Bytes::new(Vec::new()).expect("none is within the limit");
    let end = End { id: before, instance, generation: 1, exit: Exit::Code(1), ended_at_ms: 0, ran_ms: 1, was_ready: false, out_of_memory: false, process_limit: false, memory_peak: 0, last_output, not_kept: 0 };
    r.control.ended(one, &[end]);
    tokio::time::sleep(Duration::from_millis(200)).await;
    hears(now, 4200);
    let figures = async || {
        let s = r.control.standing().await.expect("the figures");
        let of = s.controllers.iter().find(|c| c.name == controller).expect("the controller").written;
        (s.audits, of, s.controllers.iter().map(|c| c.missed).sum::<u64>())
    };
    let (audits, written, _) = figures().await;
    tokio::time::sleep(Duration::from_millis(6000)).await;
    let after = figures().await;
    assert!(audits == 0 && after.0 > 0 && after.1 > written, "{controller} was to write once its time had come: {written}, {after:?}");
    assert_eq!(after.2, 0, "an audit found what {controller} was not asked for");
    running.abort();
}

/// Each with what divides the time it waits for, so that it is 5 s.
#[tokio::test(flavor = "multi_thread")]
async fn a_later_report_forgets_no_failure_earlier() {
    a_later_report_dates_nothing_earlier("instances", 120, true).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_later_report_decides_no_outcome_earlier() {
    a_later_report_dates_nothing_earlier("outcomes", 2, true).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_later_report_opens_no_diagnosis_earlier() {
    a_later_report_dates_nothing_earlier("diagnoses", 2, false).await;
}
