//! What a node should have, made area by area. An area says which kinds its items are made of, and
//! from which rows it made them, so a change makes only the areas and the nodes read again that it
//! is about. A row that makes no item costs that item and no other.

mod calls;
mod instances;

use ng_control::{LeftOut, Look, Named, Seen};
use ng_crypto::sha256;
use ng_model::{Hash, Id, Index};
use ng_nodeproto::frame::encode;
use ng_nodeproto::v1::{Item, ItemId, ToNode};
use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

/// One sort of what a node is sent. The crate's own are in [`areas`].
pub trait Area: Send + Sync {
    /// A change of any other kind does not make it read again.
    fn kinds(&self) -> &'static [&'static str];
    /// Err: the store could not be read. What is wrong with a row is in what is left out.
    fn items(&self, look: &Look<'_>, node: Id) -> Result<Made, String>;
}

/// The areas made from the store alone. Each is a file here and a line in this list.
pub fn areas() -> Vec<Box<dyn Area>> {
    vec![Box::new(instances::Instances), Box::new(calls::Calls)]
}

/// What an area comes to, and what may change that: a change of a row of its kinds that it was
/// made from, that is about one of those or refers to one, or that takes a name it waits for.
#[derive(Default)]
pub struct Made {
    pub items: Vec<Item>,
    pub left_out: Vec<LeftOut>,
    /// Every row it read, or looked for by its identity. The node is among them unsaid.
    pub from: BTreeSet<Id>,
    /// What it would have read by its name, had it been there.
    pub waits: BTreeSet<Named>,
}

/// One area's part of a node's set.
struct Part {
    /// Those not sent yet: what was sent is kept by its hash alone.
    items: Vec<Item>,
    hashes: BTreeMap<ItemId, Hash>,
    left_out: Vec<LeftOut>,
    from: BTreeSet<Id>,
    waits: BTreeSet<Named>,
}

/// A node's whole set.
pub(crate) struct Set {
    areas: Arc<[Box<dyn Area>]>,
    node: Id,
    /// It is the node's set at this index.
    pub at: Index,
    parts: Vec<Part>,
}

impl Part {
    fn read(area: &dyn Area, look: &Look<'_>, node: Id) -> Result<Part, String> {
        let Made { items, mut left_out, mut from, waits } = area.items(look, node)?;
        from.insert(node);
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

    /// Whether what changed may make other items.
    fn rests_on(&self, area: &dyn Area, look: &Look<'_>, changes: &[(Id, String)]) -> Result<bool, String> {
        for (id, _) in changes.iter().filter(|(_, kind)| area.kinds().contains(&kind.as_str())) {
            if self.from.contains(id) {
                return Ok(true);
            }
            let Some(Seen { tenant, kind, name, target, .. }) = look.object(*id)? else { continue };
            let leads = look.refers_to(*id, None)?.into_iter().chain(target).any(|to| self.from.contains(&to));
            if leads || self.waits.contains(&Named { tenant, kind, name }) {
                return Ok(true);
            }
        }
        Ok(false)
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
        let parts = areas.iter().map(|area| Part::read(&**area, look, node)).collect::<Result<_, _>>()?;
        Ok(Set { areas, node, at: look.point, parts })
    }

    /// Brings it to the look's point, reading only the areas that something changed for. False:
    /// that is none.
    pub fn follow(&mut self, look: &Look<'_>) -> Result<bool, String> {
        let changes = look.changed(self.at)?;
        let mut any = false;
        for (area, part) in self.areas.iter().zip(&mut self.parts) {
            // None: anything may have changed.
            let again = match &changes {
                Some(c) => part.rests_on(&**area, look, c)?,
                None => true,
            };
            any |= again;
            if again {
                *part = Part::read(&**area, look, self.node)?;
            }
        }
        self.at = look.point;
        Ok(any)
    }

    pub fn hashes(&self) -> BTreeMap<ItemId, Hash> {
        self.parts.iter().flat_map(|p| &p.hashes).map(|(id, h)| (*id, *h)).collect()
    }

    /// The items read since this was last asked.
    pub fn take_items(&mut self) -> Vec<Item> {
        self.parts.iter_mut().flat_map(|p| std::mem::take(&mut p.items)).collect()
    }

    pub fn left_out(&self) -> Vec<LeftOut> {
        self.parts.iter().flat_map(|p| &p.left_out).cloned().collect()
    }
}

/// Whether a node delivers something, as the row of its facts names it, with that row. What changes
/// with no new generation can come to a node that was chosen before it was asked for.
fn delivers(look: &Look<'_>, node: Id, what: &str) -> Result<(bool, Option<Id>), String> {
    let Some(facts) = look.referring(node, "node_facts", "node")?.pop() else { return Ok((false, None)) };
    let named = facts.value("delivers").as_array().is_some_and(|all| all.iter().any(|d| d == what));
    Ok((named, Some(facts.id)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use ng_admission::Admission;
    use ng_authz::{Auth, add_token};
    use ng_control::{Control, Decision, DecisionRow, Watched, controllers};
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
            let control = Control::new(store, admission.clone(), controllers()).await.expect("the runtime");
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
            self.write("sessions", DecisionRow::Insert { id, kind: "node_facts".into(), name: name.into(), fields: given }).await;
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
        assert_eq!(r.control.standing().await.expect("the figures").3, 1);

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
