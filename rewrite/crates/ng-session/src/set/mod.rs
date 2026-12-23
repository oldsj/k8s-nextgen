//! What a node should have, made part by part. A decision that puts something on the node, such as
//! a placement, is a part's root, and an area is the items of one sort that come of such roots. A
//! part names every row it was made from, so a change makes only those parts again that rest on it.
//! A row that makes no item costs that item and no other.

mod calls;
mod instances;
mod volumes;

use ng_control::{LeftOut, Look, Named, Seen};
use ng_crypto::sha256;
use ng_model::{Hash, Id, Index};
use ng_nodeproto::frame::encode;
use ng_nodeproto::v1::{Item, ItemId, ToNode};
use std::cell::RefCell;
use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

/// One sort of what a node is sent. The crate's own are in [`areas`].
pub trait Area: Send + Sync {
    /// The kind of its roots. Each names its node in the field `node`.
    fn root(&self) -> &'static str;
    /// What else its items are made of. A change of any other kind makes none again.
    fn kinds(&self) -> &'static [&'static str];
    /// What comes of one root. Err: the store could not be read. What is wrong with a row is in
    /// what is left out.
    fn items(&self, on: &On<'_, '_>, root: &Seen) -> Result<Made, String>;
}

/// The areas made from the store alone. Each is a file here and a line in this list.
pub fn areas() -> Vec<Box<dyn Area>> {
    vec![Box::new(instances::Instances), Box::new(calls::Calls), Box::new(volumes::Volumes)]
}

/// The store at one point, as every part of a node's set reads it: an object that several rest on
/// is read once.
pub struct On<'l, 'a> {
    pub look: &'l Look<'a>,
    /// What the node delivers, as the row of its facts names it. What changes with no new
    /// generation can come to a node that was chosen before it was asked for.
    delivers: Arc<BTreeSet<String>>,
    read: RefCell<BTreeMap<Id, Option<Arc<Seen>>>>,
}

fn delivers(look: &Look<'_>, node: Id) -> Result<Arc<BTreeSet<String>>, String> {
    let facts = look.referring(node, "node_facts", "node")?.pop();
    let named = facts.iter().flat_map(|f| f.value("delivers").as_array()).flatten();
    Ok(Arc::new(named.filter_map(|d| d.as_str()).map(str::to_owned).collect()))
}

impl<'l, 'a> On<'l, 'a> {
    fn new(look: &'l Look<'a>, delivers: Arc<BTreeSet<String>>) -> On<'l, 'a> {
        On { look, delivers, read: RefCell::default() }
    }

    pub fn object(&self, id: Id) -> Result<Option<Arc<Seen>>, String> {
        if let Some(seen) = self.read.borrow().get(&id) {
            return Ok(seen.clone());
        }
        let seen = self.look.object(id)?.map(Arc::new);
        self.read.borrow_mut().insert(id, seen.clone());
        Ok(seen)
    }

    pub fn delivers(&self, what: &str) -> bool {
        self.delivers.contains(what)
    }
}

/// What a root comes to in one area, and what may change that: a change of a row that it was made
/// from, of one that is about one of those or refers to one, or of one that takes a name it waits
/// for.
#[derive(Default)]
pub struct Made {
    pub items: Vec<Item>,
    pub left_out: Vec<LeftOut>,
    /// Every row it read, or looked for by its identity. The root is among them unsaid.
    pub from: BTreeSet<Id>,
    /// What it would have read by its name, had it been there.
    pub waits: BTreeSet<Named>,
}

/// What a node's set has of one root, in one area.
struct Part {
    /// Those not sent yet: what was sent is kept by its hash alone.
    items: Vec<Item>,
    hashes: BTreeMap<ItemId, Hash>,
    left_out: Vec<LeftOut>,
    from: BTreeSet<Id>,
    waits: BTreeSet<Named>,
}

/// A part, by its area's place in the list and its root.
type Of = (usize, Id);

/// A node's whole set.
pub(crate) struct Set {
    areas: Arc<[Box<dyn Area>]>,
    node: Id,
    /// It is the node's set at this index.
    pub at: Index,
    delivers: Arc<BTreeSet<String>>,
    parts: BTreeMap<Of, Part>,
    /// The parts that rest on a row, and those that wait for a name.
    from: BTreeMap<Id, BTreeSet<Of>>,
    waits: BTreeMap<Named, BTreeSet<Of>>,
}

impl Part {
    fn read(area: &dyn Area, on: &On<'_, '_>, root: &Seen) -> Result<Part, String> {
        let Made { items, mut left_out, from, waits } = area.items(on, root)?;
        let (mut kept, mut hashes) = (Vec::new(), BTreeMap::new());
        for item in items {
            let id = item.id();
            let json = item.json().map_err(|e| e.to_string())?;
            let put = ToNode::Put(item);
            // It would end the session, and every session after it.
            if let Err(e) = encode(&put) {
                left_out.push(LeftOut { object: about(&id), item: id, why: e.to_string() });
                continue;
            }
            hashes.insert(id, Hash(sha256(&json)));
            if let ToNode::Put(item) = put {
                kept.push(item);
            }
        }
        Ok(Part { items: kept, hashes, left_out, from, waits })
    }
}

/// The object an item is of.
fn about(item: &ItemId) -> Id {
    match item {
        ItemId::Instance(id) | ItemId::Volume(id) | ItemId::Gateway(id) | ItemId::Route(id) | ItemId::Certificate(id) | ItemId::SignIn(id) | ItemId::LiveSignIn(id) => *id,
        ItemId::SecretVersion { secret, .. } => *secret,
        ItemId::Call { callee, .. } => *callee,
    }
}

impl Set {
    pub fn read(areas: Arc<[Box<dyn Area>]>, look: &Look<'_>, node: Id) -> Result<Set, String> {
        let on = On::new(look, delivers(look, node)?);
        let mut set = Set { areas: Arc::clone(&areas), node, at: look.point, delivers: Arc::clone(&on.delivers), parts: BTreeMap::new(), from: BTreeMap::new(), waits: BTreeMap::new() };
        for (n, area) in areas.iter().enumerate() {
            for root in look.referring(node, area.root(), "node")? {
                set.put((n, root.id), Part::read(&**area, &on, &root)?);
            }
        }
        Ok(set)
    }

    /// Brings it to the look's point, making only the parts again that something changed for.
    /// False: that is none. After an error it is not the node's set.
    pub fn follow(&mut self, look: &Look<'_>) -> Result<bool, String> {
        let changes = match look.changed(self.at)? {
            Some(changes) if changes.iter().any(|(_, kind)| kind == "node_facts") && delivers(look, self.node)? != self.delivers => None,
            changes => changes,
        };
        // None: anything may have changed. What the node delivers, any part may rest on.
        let Some(changes) = changes else {
            *self = Set::read(Arc::clone(&self.areas), look, self.node)?;
            return Ok(true);
        };
        let on = On::new(look, Arc::clone(&self.delivers));
        let areas = Arc::clone(&self.areas);
        let mut again = BTreeSet::new();
        for (id, kind) in &changes {
            let of: Vec<usize> = (0..areas.len()).filter(|n| areas[*n].root() == kind || areas[*n].kinds().contains(&kind.as_str())).collect();
            let Some(row) = (if of.is_empty() { None } else { on.object(*id)? }) else { continue };
            let leads: BTreeSet<Id> = look.refers_to(*id, None)?.into_iter().chain(row.target).chain([*id]).collect();
            let named = Named { tenant: row.tenant, kind: row.kind.clone(), name: row.name.clone() };
            let rest = leads.iter().filter_map(|to| self.from.get(to)).chain(self.waits.get(&named)).flatten();
            again.extend(rest.filter(|(n, _)| of.contains(n)));
            let root = |n: &usize| areas[*n].root() == kind && (leads.contains(&self.node) || self.parts.contains_key(&(*n, *id)));
            again.extend(of.iter().copied().filter(root).map(|n| (n, *id)));
        }
        for (n, id) in &again {
            self.take((*n, *id));
            let here = look.refers_to(*id, Some("node"))?.contains(&self.node);
            if let Some(root) = on.object(*id)?.filter(|r| r.live() && here) {
                self.put((*n, *id), Part::read(&*areas[*n], &on, &root)?);
            }
        }
        self.at = look.point;
        Ok(!again.is_empty())
    }

    fn put(&mut self, of: Of, part: Part) {
        for id in &part.from {
            self.from.entry(*id).or_default().insert(of);
        }
        for name in &part.waits {
            self.waits.entry(name.clone()).or_default().insert(of);
        }
        self.parts.insert(of, part);
    }

    fn take(&mut self, of: Of) {
        fn less<K: Ord>(all: &mut BTreeMap<K, BTreeSet<Of>>, key: &K, of: Of) {
            if let Some(parts) = all.get_mut(key) {
                parts.remove(&of);
                if parts.is_empty() {
                    all.remove(key);
                }
            }
        }
        let Some(part) = self.parts.remove(&of) else { return };
        part.from.iter().for_each(|id| less(&mut self.from, id, of));
        part.waits.iter().for_each(|name| less(&mut self.waits, name, of));
    }

    pub fn hashes(&self) -> BTreeMap<ItemId, Hash> {
        self.parts.values().flat_map(|p| &p.hashes).map(|(id, h)| (*id, *h)).collect()
    }

    /// The items read since this was last asked.
    pub fn take_items(&mut self) -> Vec<Item> {
        self.parts.values_mut().flat_map(|p| std::mem::take(&mut p.items)).collect()
    }

    pub fn left_out(&self) -> Vec<LeftOut> {
        self.parts.values().flat_map(|p| &p.left_out).cloned().collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ng_admission::Admission;
    use ng_authz::{Auth, add_token};
    use ng_control::{Clocks, Control, Decision, DecisionRow, Watched, controllers};
    use ng_memstore::MemStore;
    use ng_model::Gen;
    use ng_nodeproto::v1::{Call, Report, SessionNo};
    use serde_json::{Map, Value as Json, json};
    use std::path::PathBuf;
    use std::sync::Arc;
    use std::time::Duration;

    const SESSION: SessionNo = SessionNo { generation: Gen(1), term: 1, count: 1 };

    struct Rig {
        folder: PathBuf,
        admission: Admission,
        token: String,
        control: Control,
    }

    impl Drop for Rig {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.folder);
        }
    }

    fn fields(j: Json) -> Map<String, Json> {
        let Json::Object(m) = j else { panic!("fields are an object") };
        m
    }

    fn workload(name: &str, more: Json) -> Json {
        let mut f = fields(json!({"image": "a.example/page:1", "ports": [{"port": 80}]}));
        f.extend(fields(more));
        json!({"op": "put", "kind": "workload", "name": name, "fields": f})
    }

    impl Rig {
        async fn new(name: &str) -> Rig {
            let folder = std::env::temp_dir().join(format!("ng-session-{name}-{}", std::process::id()));
            std::fs::create_dir_all(&folder).expect("a folder for the tokens");
            let file = folder.join("tokens");
            let token = add_token(&file, "ann", "admin", "root", "never", None).expect("a token");
            let auth = Arc::new(Auth::open(&file).expect("the token file"));
            let store = Arc::new(Watched::new(Arc::new(MemStore::new())));
            let admission = Admission::open(Arc::clone(&store), auth).await.expect("admission");
            let control = Control::new(store, admission.clone(), controllers(), Clocks::default()).await.expect("the runtime");
            tokio::spawn(control.clone().run());
            Rig { folder, admission, token, control }
        }

        async fn apply(&self, changes: Json) {
            let body = json!({"tenant": "root", "changeset": {"changes": changes}}).to_string();
            let (status, answer) = self.admission.apply(&self.token, body.as_bytes()).await;
            assert_eq!(status, 200, "{body}: {answer}");
        }

        async fn write(&self, controller: &str, row: DecisionRow) {
            let at = self.control.read(|look| Ok(look.point)).await.expect("a read");
            let d = Decision { reason: "a test".into(), reads: Vec::new(), rows: vec![row] };
            self.control.decide(controller, at, d).await.expect("a decision");
        }

        async fn seen(&self, kind: &str, name: &str) -> Seen {
            self.control.read(|look| look.named(kind, name)).await.expect("a read").expect("the object")
        }

        /// A node that is heard, with this much to give.
        async fn node(&self, name: &str, offered: u64, delivers: Json) -> Id {
            self.apply(json!([{"op": "put", "kind": "node", "name": name, "fields": {"actor": name}}])).await;
            let given = fields(json!({"node": name, "arch": "arm64", "kernel": "k", "runtime": "r", "cpus": 4, "classes": ["sandbox"], "delivers": delivers,
                "memory": {"offered": offered, "kept": 1 << 30}, "disk": {"used": 0, "free": 1}}));
            let id = self.control.fresh().expect("an identity");
            self.write("sessions", DecisionRow::Insert { id, kind: "node_facts".into(), name: name.into(), about: None, fields: given }).await;
            let node = self.seen("node", name).await.id;
            self.control.heard(node, Report { session: SESSION, seq: 1, applied: None, executions: Vec::new(), volumes: Vec::new(), gateways: Vec::new(), signed_out: Vec::new(), facts: None });
            node
        }

        /// The instance of a workload, once it is placed.
        async fn instance(&self, workload: &str) -> Seen {
            let id = self.seen("workload", workload).await.id;
            for _ in 0..100 {
                if let Some(i) = self.control.read(|look| look.referring(id, "instance", "workload")).await.expect("a read").pop() {
                    return i;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            panic!("{workload} is not placed");
        }

        async fn set(&self, node: Id) -> Set {
            self.control.read(|look| Set::read(areas().into(), look, node)).await.expect("a set")
        }
    }

    /// A row that makes no item costs that item, and the node's other instances run on. Admission
    /// refuses every such declaration, so the row here is a decision's.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_bad_row_costs_one_item_and_a_change_reads_only_what_rests_on_it() {
        let r = Rig::new("set").await;
        let one = r.node("one", 2 << 30, json!(["calls"])).await;
        let two = r.node("two", 8 << 30, json!([])).await;
        r.apply(json!([workload("good", json!({})), workload("bad", json!({})), workload("caller", json!({"calls": ["bad"]}))])).await;
        let (good, bad, caller) = (r.instance("good").await, r.instance("bad").await, r.instance("caller").await);
        assert_eq!((good.text("node"), bad.text("node"), caller.text("node")), ("two", "two", "one"));

        let call = ItemId::Call { caller: caller.id, callee: bad.target.expect("a workload") };
        let (mut first, mut second) = (r.set(one).await, r.set(two).await);
        let both = BTreeSet::from([ItemId::Instance(good.id), ItemId::Instance(bad.id)]);
        assert_eq!(second.hashes().into_keys().collect::<BTreeSet<_>>(), both);
        let calls = |set: &mut Set| {
            let of = |item| if let Item::Call(Call { name, ports, at, .. }) = item { Some((name.to_string(), ports.len(), at.iter().map(|c| c.instance).collect::<Vec<_>>())) } else { None };
            set.take_items().into_iter().find_map(of)
        };
        assert_eq!(calls(&mut first), Some(("bad".into(), 1, vec![bad.id])));

        // A change of what neither holds nor calls makes neither read again.
        r.apply(json!([workload("good", json!({"stop_grace": "20s"}))])).await;
        let follow = async |set: &mut Set| r.control.read(|look| set.follow(look)).await.expect("a read");
        assert_eq!((follow(&mut first).await, follow(&mut second).await), (false, true));

        r.write("instances", DecisionRow::Update { id: bad.id, prev: bad.rev, fields: fields(json!({"address": "nowhere"})) }).await;
        assert_eq!((follow(&mut first).await, follow(&mut second).await), (true, true));
        assert_eq!(second.hashes().into_keys().collect::<Vec<_>>(), [ItemId::Instance(good.id)]);
        assert_eq!(calls(&mut first), Some(("bad".into(), 1, vec![])));
        let left: Vec<_> = first.left_out().into_iter().chain(second.left_out()).map(|l| (l.object, l.item, l.why.contains("address"))).collect();
        assert_eq!(left, [(caller.target.expect("a workload"), call, true), (bad.target.expect("a workload"), ItemId::Instance(bad.id), true)]);
        r.control.left_out(two, SESSION, second.left_out());
        assert_eq!(r.control.standing().await.expect("the figures").left_out, 1);

        // Its node was chosen when it delivered calls.
        let f = r.seen("node_facts", "one").await;
        r.write("sessions", DecisionRow::Update { id: f.id, prev: f.rev, fields: fields(json!({"delivers": []})) }).await;
        assert!(follow(&mut first).await);
        assert_eq!(first.hashes().into_keys().collect::<Vec<_>>(), [ItemId::Instance(caller.id)]);
        assert!(first.left_out().iter().any(|l| l.item == call && l.why.contains("does not deliver")), "{:?}", first.left_out());
    }

    /// What is called may be declared after its caller runs, and nothing of the caller's changes
    /// with it. What takes a name that a set waits for makes that set another.
    #[tokio::test(flavor = "multi_thread")]
    async fn what_is_called_may_come_after_its_caller() {
        let r = Rig::new("late").await;
        let one = r.node("one", 2 << 30, json!(["calls"])).await;
        r.apply(json!([workload("caller", json!({"calls": ["callee"]}))])).await;
        let caller = r.instance("caller").await;
        let mut set = r.set(one).await;
        assert_eq!(set.hashes().into_keys().collect::<Vec<_>>(), [ItemId::Instance(caller.id)]);
        let follow = async |set: &mut Set| r.control.read(|look| set.follow(look)).await.expect("a read");
        r.apply(json!([workload("another", json!({"memory": "64Gi"}))])).await;
        assert!(!follow(&mut set).await, "a name it does not wait for");
        r.apply(json!([workload("callee", json!({"memory": "64Gi"}))])).await;
        assert!(follow(&mut set).await, "the name it waits for");
        let callee = r.seen("workload", "callee").await.id;
        assert!(set.hashes().contains_key(&ItemId::Call { caller: caller.id, callee }), "{:?}", set.hashes());
    }
}
