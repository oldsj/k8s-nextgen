//! What a node should have, made part by part. A decision that puts something on the node, such as
//! a placement, is a part's root, and an area is the items of one sort that come of such roots. A
//! part names every row it was made from, so a change makes only those parts again that rest on it.
//! A row that makes no item costs that item and no other.

mod backups;
mod calls;
mod domains;
mod gateways;
mod instances;
mod secrets;
mod volumes;

pub(crate) use instances::hash_of;

use ng_control::{LeftOut, Look, Named, Seen};
use ng_crypto::sha256;
use ng_model::{Hash, Id, Index};
use ng_nodeproto::frame::encode;
use ng_nodeproto::v1::{Delivers, Item, ItemId, ToNode};
use ng_secrets::Secrets;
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

/// The areas of this crate. Each is a file here and a line in this list. The values of secrets are
/// the one thing in them that the store does not hold.
pub fn areas(values: Secrets) -> Vec<Box<dyn Area>> {
    vec![Box::new(instances::Instances), Box::new(calls::Calls), Box::new(volumes::Volumes(values.clone())), Box::new(backups::Backups(values.clone())), Box::new(secrets::Values(values.clone())), Box::new(gateways::Gateways(values))]
}

/// The store at one point, as every part of a node's set reads it: an object that several rest on
/// is read once.
pub struct On<'l, 'a> {
    pub look: &'l Look<'a>,
    /// The wall clock, in milliseconds: what is over by it is not sent.
    pub wall: i64,
    /// What the node delivers, as the row of its facts has it. What changes with no new
    /// generation can come to a node that was chosen before it was asked for.
    delivers: Arc<Vec<Delivers>>,
    read: RefCell<BTreeMap<Id, Option<Arc<Seen>>>>,
}

/// A word that a later release wrote is passed over: nothing here asks for it.
fn delivers(look: &Look<'_>, node: Id) -> Result<Arc<Vec<Delivers>>, String> {
    let facts = look.referring(node, "node_facts", "node")?.pop();
    let named = facts.iter().flat_map(|f| f.value("delivers").as_array()).flatten();
    Ok(Arc::new(named.filter_map(|d| Delivers::from_word(d.as_str()?)).collect()))
}

impl<'l, 'a> On<'l, 'a> {
    fn new(look: &'l Look<'a>, delivers: Arc<Vec<Delivers>>, wall: i64) -> On<'l, 'a> {
        On { look, wall, delivers, read: RefCell::default() }
    }

    pub fn object(&self, id: Id) -> Result<Option<Arc<Seen>>, String> {
        if let Some(seen) = self.read.borrow().get(&id) {
            return Ok(seen.clone());
        }
        let seen = self.look.object(id)?.map(Arc::new);
        self.read.borrow_mut().insert(id, seen.clone());
        Ok(seen)
    }

    pub fn delivers(&self, what: Delivers) -> bool {
        self.delivers.contains(&what)
    }
}

/// What a root comes to in one area, and what may change that: a change of a row that it was made
/// from, of one that is about one of those or refers to one, of one in a tenant that it was made
/// from, or of one that takes a name it waits for.
#[derive(Default)]
pub struct Made {
    pub items: Vec<Item>,
    pub left_out: Vec<LeftOut>,
    /// Every row it read, or looked for by its identity. The root is among them unsaid.
    pub from: BTreeSet<Id>,
    /// What it would have read by its name, had it been there. No name: every object of that kind in
    /// that tenant, there or not.
    pub waits: BTreeSet<Named>,
    /// It lacks something that the store does not hold, so no change says when that is there. It is
    /// made again with whatever changes next: the diagnosis that such a thing has ends with a change.
    pub again: bool,
}

/// What a node's set has of one root, in one area.
struct Part {
    /// Those not sent yet: what was sent is kept by its hash alone.
    items: Vec<Item>,
    hashes: BTreeMap<ItemId, Hash>,
    left_out: Vec<LeftOut>,
    from: BTreeSet<Id>,
    waits: BTreeSet<Named>,
    again: bool,
}

/// A part, by its area's place in the list and its root.
type Of = (usize, Id);

/// A node's whole set.
pub(crate) struct Set {
    areas: Arc<[Box<dyn Area>]>,
    node: Id,
    /// It is the node's set at this index.
    pub at: Index,
    /// The node was removed, so this is no node's set.
    pub gone: bool,
    delivers: Arc<Vec<Delivers>>,
    parts: BTreeMap<Of, Part>,
    /// The parts that rest on a row, and those that wait for a name.
    from: BTreeMap<Id, BTreeSet<Of>>,
    waits: BTreeMap<Named, BTreeSet<Of>>,
}

impl Part {
    fn read(area: &dyn Area, on: &On<'_, '_>, root: &Seen) -> Result<Part, String> {
        let Made { items, mut left_out, mut from, waits, again } = area.items(on, root)?;
        from.insert(root.id);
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
        Ok(Part { items: kept, hashes, left_out, from, waits, again })
    }
}

/// The object an item is of.
fn about(item: &ItemId) -> Id {
    match item {
        ItemId::Instance(id) | ItemId::Volume(id) | ItemId::Gateway(id) | ItemId::Route(id) | ItemId::Certificate(id) | ItemId::SignIn(id) | ItemId::LiveSignIn(id) | ItemId::Backup(id) => *id,
        ItemId::SecretVersion { secret, .. } => *secret,
        ItemId::Call { callee, .. } => *callee,
    }
}

impl Set {
    pub fn read(areas: Arc<[Box<dyn Area>]>, look: &Look<'_>, node: Id, wall: i64) -> Result<Set, String> {
        let on = On::new(look, delivers(look, node)?, wall);
        let mut set = Set { areas: Arc::clone(&areas), node, at: look.point, gone: !look.is_live(node)?, delivers: Arc::clone(&on.delivers), parts: BTreeMap::new(), from: BTreeMap::new(), waits: BTreeMap::new() };
        for (n, area) in areas.iter().enumerate() {
            for root in look.referring(node, area.root(), "node")? {
                set.put((n, root.id), Part::read(&**area, &on, &root)?);
            }
        }
        Ok(set)
    }

    /// Brings it to the look's point, making only the parts again that something changed for.
    /// False: that is none. After an error it is not the node's set.
    pub fn follow(&mut self, look: &Look<'_>, wall: i64) -> Result<bool, String> {
        let changes = match look.changed(self.at)? {
            Some(changes) if changes.iter().any(|(_, kind)| kind == "node_facts") && delivers(look, self.node)? != self.delivers => None,
            changes => changes,
        };
        // None: anything may have changed. What the node delivers, any part may rest on.
        let Some(changes) = changes else {
            *self = Set::read(Arc::clone(&self.areas), look, self.node, wall)?;
            return Ok(true);
        };
        self.gone = self.gone || changes.iter().any(|(id, _)| *id == self.node) && !look.is_live(self.node)?;
        let on = On::new(look, Arc::clone(&self.delivers), wall);
        let areas = Arc::clone(&self.areas);
        let mut again: BTreeSet<Of> = self.parts.iter().filter(|(_, part)| part.again).map(|(of, _)| *of).collect();
        for (id, kind) in &changes {
            let of: Vec<usize> = (0..areas.len()).filter(|n| areas[*n].root() == kind || areas[*n].kinds().contains(&kind.as_str())).collect();
            let Some(row) = (if of.is_empty() { None } else { on.object(*id)? }) else { continue };
            let leads: BTreeSet<Id> = look.refers_to(*id, None)?.into_iter().chain(row.target).chain([*id, row.tenant]).collect();
            let named = Named { tenant: row.tenant, kind: row.kind.clone(), name: row.name.clone() };
            let any = Named { name: String::new(), ..named.clone() };
            let rest = leads.iter().filter_map(|to| self.from.get(to)).chain(self.waits.get(&named)).chain(self.waits.get(&any)).flatten();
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

    /// The items read since this was last asked, each once: two instances may read one secret.
    pub fn take_items(&mut self) -> Vec<Item> {
        let all = self.parts.values_mut().flat_map(|p| std::mem::take(&mut p.items));
        all.map(|item| (item.id(), item)).collect::<BTreeMap<_, _>>().into_values().collect()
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
    use ng_control::{Clocks, Control, Decision, DecisionRow, Make, Own, SIGN_IN_KEY, Watched, controllers, meant};
    use ng_crypto::{RootKey, RouteAuthority, RouteKey, SealKey, pem, public_half};
    use ng_memstore::MemStore;
    use ng_model::{Gen, Read};
    use ng_model::Vouch;
    use ng_nodeproto::bounded::UpTo;
    use ng_nodeproto::v1::{Call, RegistryLogin, Report, SecretAt, SecretTo, SessionNo, Who};
    use serde_json::{Map, Value as Json, json};
    use std::path::PathBuf;
    use std::sync::{Arc, Mutex};
    use std::time::Duration;

    const SESSION: SessionNo = SessionNo { generation: Gen(1), term: 1, count: 1 };

    struct Rig {
        folder: PathBuf,
        admission: Admission,
        token: String,
        control: Control,
        secrets: Secrets,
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
            Rig::of(name, ng_kinds::seed().expect("the seed")).await
        }

        async fn of(name: &str, seed: ng_kinds::Seed) -> Rig {
            let folder = std::env::temp_dir().join(format!("ng-session-{name}-{}", std::process::id()));
            std::fs::create_dir_all(&folder).expect("a folder for the tokens");
            let file = folder.join("tokens");
            let token = add_token(&file, "ann", "admin", "root", "never", None).expect("a token");
            let auth = Arc::new(Auth::open(&file).expect("the token file"));
            let store = Arc::new(Watched::new(Arc::new(MemStore::new())));
            let admission = Admission::open_with(Arc::clone(&store), auth, seed).await.expect("admission");
            let control = Control::new(store, admission.clone(), controllers(), Vec::new(), Clocks::default()).await.expect("the runtime");
            tokio::spawn(control.clone().run());
            let key = SealKey::new(&RootKey::parse(&"5a".repeat(32)).expect("a root key")).expect("a key");
            let secrets = Secrets::open(None, key).expect("values held in memory");
            admission.keep_values(secrets.vault()).await.expect("the values");
            Rig { folder, admission, token, control, secrets }
        }

        async fn apply(&self, changes: Json) {
            let body = json!({"tenant": "root", "changeset": {"changes": changes}}).to_string();
            let (status, answer) = self.admission.apply(&self.token, body.as_bytes()).await;
            assert_eq!(status, 200, "{body}: {answer}");
        }

        async fn secret(&self, name: &str, value: &str, request: u8) {
            let body = json!({"tenant": "root", "name": name, "request_id": format!("00000000-0000-7000-8000-0000000000{request:02x}"), "set": {"password": value}}).to_string();
            let (status, answer) = self.secrets.change(&self.admission, &self.token, body.as_bytes(), false).await;
            assert_eq!(status, 200, "{answer}");
        }

        async fn write(&self, controller: &str, row: DecisionRow) {
            self.decide(controller, vec![row], Vec::new()).await;
        }

        /// It is made from every node, as one that names a node must be.
        async fn decide(&self, controller: &str, rows: Vec<DecisionRow>, own: Vec<Own>) {
            let read = self.control.read(|look| Ok((look.point, look.every("node")?.iter().map(|n| Read { id: n.id, rev: n.rev }).collect())));
            let (at, reads) = read.await.expect("a read");
            self.control.decide(controller, at, Decision { reason: "a test".into(), reads, rows, own }).await.expect("a decision");
        }

        async fn seen(&self, kind: &str, name: &str) -> Seen {
            self.control.read(|look| look.named(kind, name)).await.expect("a read").expect("the object")
        }

        /// A node that is heard, with this much to give.
        async fn node(&self, name: &str, offered: u64, delivers: Json) -> Id {
            self.apply(json!([{"op": "put", "kind": "node", "name": name, "fields": {"actor": name}}])).await;
            let given = fields(json!({"node": name, "arch": "arm64", "kernel": "k", "bundle": 0, "runtime": "r", "runtime_id": "r", "cpus": 4, "classes": ["sandbox"], "delivers": delivers,
                "memory": {"offered": offered, "kept": 1 << 30}, "disk": {"used": 0, "free": 1}, "group": {"used": 0, "free": 100u64 << 30}}));
            let id = self.control.fresh().expect("an identity");
            self.write("sessions", DecisionRow::Insert { id, kind: "node_facts".into(), name: name.into(), about: None, fields: given }).await;
            let node = self.seen("node", name).await.id;
            self.heard(node, SESSION);
            node
        }

        fn heard(&self, node: Id, session: SessionNo) {
            self.control.heard(node, Report { session, seq: 1, applied: None, executions: Vec::new(), volumes: Vec::new(), gateways: Vec::new(), signed_out: Vec::new(), backups: Vec::new(), facts: None });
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

        /// Has the instance of a workload run on another node, which no controller does while there is
        /// no path between nodes.
        async fn moved(&self, workload: &str, node: &str) -> Seen {
            let i = self.instance(workload).await;
            let of = i.target.expect("a workload");
            let p = self.control.read(|look| look.referring(of, "placement", "workload")).await.expect("a read").pop().expect("a placement");
            let there = |row: &Seen| DecisionRow::Update { id: row.id, prev: row.rev, fields: fields(json!({"node": node})) };
            self.decide("instances", vec![there(&i), there(&p)], Vec::new()).await;
            self.instance(workload).await
        }

        async fn set(&self, node: Id) -> Set {
            self.control.read(|look| Set::read(areas(self.secrets.clone()).into(), look, node, self.control.wall())).await.expect("a set")
        }
    }

    /// A row that makes no item costs that item, and the node's other instances run on. Admission
    /// refuses every such declaration, so the row here is a decision's.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_bad_row_costs_one_item_and_a_change_reads_only_what_rests_on_it() {
        let r = Rig::new("set").await;
        let one = r.node("one", 2 << 30, json!(["calls"])).await;
        r.apply(json!([workload("good", json!({})), workload("bad", json!({})), workload("caller", json!({"calls": ["bad"]}))])).await;
        let caller = r.instance("caller").await;
        let two = r.node("two", 8 << 30, json!([])).await;
        let (good, bad) = (r.moved("good", "two").await, r.moved("bad", "two").await);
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
        let follow = async |set: &mut Set| r.control.read(|look| set.follow(look, r.control.wall())).await.expect("a read");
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

    /// A name that is deleted and declared again is another object. Nothing that a placement copied
    /// tells the two apart: a secret made again begins at version 1.
    #[tokio::test(flavor = "multi_thread")]
    async fn what_is_made_again_under_its_name_is_another_object() {
        let r = Rig::new("again").await;
        let one = r.node("one", 2 << 30, json!(["secrets", "volumes"])).await;
        let volume = json!({"op": "put", "kind": "volume", "name": "data", "fields": {"class": "pinned", "size": "1Gi"}});
        let page = || workload("page", json!({"mounts": [{"volume": "data", "path": "/data"}], "secrets": [{"secret": "1db", "field": "password", "path": "/run/secrets/password"}]}));
        let placed = async |generation| {
            for _ in 0..100 {
                let now = r.control.read(|look| look.placed_on(one)).await.expect("a read").pop();
                if let Some(p) = now.filter(|p| p.int("generation") == generation) {
                    return p;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            panic!("there is no generation {generation}");
        };
        let named = async || (r.seen("volume", "data").await.id, r.seen("secret", "1db").await.id);
        let means = |p: &Seen| meant(p, "volume", "data").zip(meant(p, "secret", "1db"));

        r.secret("1db", "Zmlyc3Q=", 1).await;
        r.apply(json!([volume, page()])).await;
        let (old, first) = (named().await, placed(1).await);
        assert_eq!(means(&first), Some(old));

        r.control.gone(one, SESSION);
        r.apply(json!([workload("page", json!({})), {"op": "delete", "kind": "volume", "name": "data"}, {"op": "delete", "kind": "secret", "name": "1db"}])).await;
        r.secret("1db", "c2Vjb25k", 2).await;
        r.apply(json!([volume, page()])).await;
        let new = named().await;
        assert!(old.0 != new.0 && old.1 != new.1);
        // Until its node is heard, what runs there is what was placed.
        tokio::time::sleep(Duration::from_millis(200)).await;
        assert_eq!(means(&placed(1).await), Some(old));

        r.heard(one, SessionNo { count: 2, ..SESSION });
        let second = placed(2).await;
        assert_eq!(means(&second), Some(new));
        for copy in ["mounts", "secrets", "secret_versions"] {
            assert_eq!(first.value(copy), second.value(copy), "{copy}");
        }
    }

    /// A value is sent to the node that runs what reads it and to no other, and a login only for an
    /// image at its registry's address: also while the workload names another image already.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_value_goes_with_what_reads_it_and_a_login_to_its_own_host() {
        let r = Rig::new("values").await;
        let one = r.node("one", 2 << 30, json!(["secrets"])).await;
        r.secret("db", "Zmlyc3Q=", 1).await;
        r.secret("pull", "dG9rZW4=", 2).await;
        let registry = |name: &str, address: &str| json!({"op": "put", "kind": "registry", "name": name, "fields": {"address": address, "user": "ann", "password": "pull", "field": "password"}});
        let page = |image: &str, registry: &str| {
            let secrets = json!([{"secret": "db", "field": "password", "path": "/run/secrets/db"}, {"secret": "db", "deliver": "environment"}]);
            workload("page", json!({"image": image, "registry": registry, "secrets": secrets}))
        };
        r.apply(json!([registry("a", "a.example/team"), registry("b", "b.example"), page("a.example/team/page:1", "a"), workload("other", json!({}))])).await;
        let i = r.instance("page").await;
        let two = r.node("two", 8 << 30, json!([])).await;
        assert_eq!((i.text("node"), r.moved("other", "two").await.text("node")), ("one", "two"));
        let (db, pull) = (r.seen("secret", "db").await.id, r.seen("secret", "pull").await.id);

        let sent = |set: &mut Set| {
            let (mut values, mut to, mut login) = (BTreeMap::new(), Vec::new(), None);
            for item in set.take_items() {
                if let Item::SecretVersion(s) = item {
                    values.insert((s.secret, s.version), s.fields.iter().map(|f| (f.name.clone(), f.value.expose().to_vec())).collect::<Vec<_>>());
                } else if let Item::Instance(i) = item {
                    (to, login) = (i.secrets, i.login);
                }
            }
            (values, to, login)
        };
        let field = |value: &str| vec![("password".to_owned(), value.as_bytes().to_vec())];
        let mut set = r.set(one).await;
        let (values, to, login) = sent(&mut set);
        assert_eq!(values, BTreeMap::from([((db, 1), field("first")), ((pull, 1), field("token"))]));
        let at = |to| SecretAt { secret: db, version: 1, field: Some("password".into()), to };
        assert_eq!(to, [at(SecretTo::File { path: "/run/secrets/db".into(), mode: UpTo::new(0o400).expect("a mode"), owner: None }), at(SecretTo::Variable("password".into()))]);
        let with = |version| Some(RegistryLogin { user: "ann".into(), secret: pull, version, field: "password".into() });
        assert_eq!(login, with(1));
        let other = r.set(two).await.hashes();
        assert!(!other.is_empty() && other.keys().all(|id| matches!(id, ItemId::Instance(_))), "{other:?}");

        // What runs gets a new password as it runs, and the one before is no more on the node.
        r.secret("pull", "bmV3", 3).await;
        let follow = async |set: &mut Set| r.control.read(|look| set.follow(look, r.control.wall())).await.expect("a read");
        assert!(follow(&mut set).await);
        let (values, _, login) = sent(&mut set);
        assert_eq!((values.get(&(pull, 2)), login, r.instance("page").await.int("generation")), (Some(&field("new")), with(2), 1));
        assert!(!set.hashes().contains_key(&ItemId::SecretVersion { secret: pull, version: 1 }));

        // A node that delivers no secrets, as one of another release, is sent neither it nor its value.
        let delivers = async |what: Json| {
            let f = r.seen("node_facts", "one").await;
            r.write("sessions", DecisionRow::Update { id: f.id, prev: f.rev, fields: fields(json!({"delivers": what})) }).await;
        };
        delivers(json!([])).await;
        assert!(follow(&mut set).await);
        assert_eq!(sent(&mut set).2, None);
        assert!(!set.hashes().keys().any(|id| matches!(id, ItemId::SecretVersion { .. })), "{:?}", set.hashes());
        assert!(set.left_out().iter().any(|l| l.item == ItemId::Instance(i.id) && l.why.contains("the login of its registry")), "{:?}", set.left_out());
        delivers(json!(["secrets"])).await;
        assert!(follow(&mut set).await);
        assert_eq!(sent(&mut set).2, with(2));

        // Nothing is placed anew while the node is silent, and what it runs is of the old image.
        r.control.gone(one, SESSION);
        r.apply(json!([page("b.example/page:1", "b")])).await;
        assert!(follow(&mut set).await);
        assert_eq!(sent(&mut set).2, None);
        assert!(!set.hashes().contains_key(&ItemId::SecretVersion { secret: pull, version: 2 }));

        // A value that is lost costs what would start with it, and nothing that runs.
        r.secrets.vault().remove(db, Some(1)).expect("removed");
        let set = r.set(one).await;
        assert_eq!(set.hashes().into_keys().collect::<Vec<_>>(), [ItemId::Instance(i.id)]);
        let left: Vec<_> = set.left_out().into_iter().map(|l| (l.object, l.item)).collect();
        assert_eq!(left, [(db, ItemId::SecretVersion { secret: db, version: 1 })]);
    }

    /// The root says which registries may be at a private address. What it says later reaches the
    /// images that its registries are at, and it alone says so: no tenant's own registry does.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_private_registry_is_the_roots_to_list() {
        let r = Rig::new("listed").await;
        let one = r.node("one", 2 << 30, json!(["secrets"])).await;
        let registry = |name: &str, address: &str| json!({"op": "put", "kind": "registry", "name": name, "fields": {"address": address}});
        r.apply(json!([{"op": "put", "kind": "tenant", "name": "home", "fields": {"memory": "1Gi"}}])).await;
        let page = json!([registry("mine", "nas.example/team"), workload("page", json!({"image": "nas.example/team/page:1", "registry": "mine"}))]);
        let body = json!({"tenant": "root/home", "changeset": {"changes": page}}).to_string();
        let (status, answer) = r.admission.apply(&r.token, body.as_bytes()).await;
        assert_eq!(status, 200, "{answer}");
        for _ in 0..100 {
            if !r.control.read(|look| look.placed_on(one)).await.expect("a read").is_empty() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let follow = async |set: &mut Set| r.control.read(|look| set.follow(look, r.control.wall())).await.expect("a read");
        let sent = |set: &mut Set| set.take_items().into_iter().map(|i| if let Item::Instance(i) = i { (i.tenant, i.private, i.login) } else { panic!("{i:?}") }).collect::<Vec<_>>();
        let home = r.seen("tenant", "home").await.id;
        let mut set = r.set(one).await;
        assert_eq!(sent(&mut set), [(home, false, None)]);

        r.apply(json!([registry("beside", "nas.example/teams"), registry("other", "nas.example:5000")])).await;
        assert!(follow(&mut set).await);
        assert_eq!(sent(&mut set), [(home, false, None)]);
        r.apply(json!([registry("nas", "nas.example")])).await;
        assert!(follow(&mut set).await);
        assert_eq!(sent(&mut set), [(home, true, None)]);
        // Another object of the root makes nothing again.
        r.apply(json!([workload("another", json!({"memory": "64Gi"}))])).await;
        assert!(!follow(&mut set).await);
        r.apply(json!([{"op": "delete", "kind": "registry", "name": "nas"}])).await;
        assert!(follow(&mut set).await);
        assert_eq!(sent(&mut set), [(home, false, None)]);
    }

    /// A route that names no gateway is served by that of the nearest tenant above it. It refers to
    /// nothing by which that gateway's part would know of it.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_gateways_part_is_made_again_with_every_route_it_serves() {
        let r = Rig::new("gateways").await;
        let one = r.node("one", 2 << 30, json!([])).await;
        r.node("two", 2 << 30, json!([])).await;
        let apply = async |tenant: &str, changes: Json| {
            let body = json!({"tenant": tenant, "changeset": {"changes": changes}}).to_string();
            let (status, answer) = r.admission.apply(&r.token, body.as_bytes()).await;
            assert_eq!(status, 200, "{body}: {answer}");
        };
        let gateway = |name: &str, node: &str, address: &str| json!({"op": "put", "kind": "gateway", "name": name, "fields": {"node": node, "address": address}});
        let tenant = |name: &str, more: Json| json!({"op": "put", "kind": "tenant", "name": name, "fields": more});
        let route = |more: Json| {
            let mut f = fields(json!({"host": "page.example.test", "to": "page", "port": 80, "who": "public"}));
            f.extend(fields(more));
            json!([{"op": "put", "kind": "route", "name": "page", "fields": f}])
        };
        let domain = json!({"domain": "example.test", "dns": "rfc2136", "dns_server": "127.0.0.1:1", "dns_key_name": "k", "credential": "dns", "directory": "https://127.0.0.1:1/directory"});
        r.apply(json!([{"op": "put", "kind": "domain", "name": "test", "fields": domain}])).await;
        r.apply(json!([gateway("near", "one", "192.0.2.7"), gateway("far", "two", "192.0.2.8"), tenant("house", json!({"gateway": "near"})), tenant("away", json!({"gateway": "far"}))])).await;
        for (above, name) in [("root/house", "a"), ("root/house/a", "b"), ("root/away", "c")] {
            apply(above, json!([tenant(name, json!({}))])).await;
        }
        for t in ["root/house/a/b", "root/away/c"] {
            apply(t, json!([workload("page", json!({"memory": "64Gi"}))])).await;
        }

        let mut set = r.set(one).await;
        let id = r.seen("gateway", "near").await.id;
        let sent = |set: &mut Set| set.take_items().into_iter().map(|i| if let Item::Gateway(g) = i { (g.id, g.address.to_string()) } else { panic!("{i:?}") }).collect::<Vec<_>>();
        assert_eq!(sent(&mut set), [(id, "192.0.2.7".to_owned())]);
        let follow = async |set: &mut Set| r.control.read(|look| set.follow(look, r.control.wall())).await.expect("a read");

        apply("root/house/a/b", route(json!({}))).await;
        assert!(follow(&mut set).await, "a route two tenants below, which names no gateway");
        apply("root/away/c", route(json!({"host": "away.example.test"}))).await;
        assert!(!follow(&mut set).await, "a route that another gateway serves");
        apply("root/away/c", route(json!({"host": "away.example.test", "gateway": "near"}))).await;
        assert!(follow(&mut set).await, "it names this one");
        r.apply(json!([tenant("house", json!({"gateway": "far"}))])).await;
        assert!(follow(&mut set).await, "the tenant has another gateway");
        apply("root/house/a/b", json!([{"op": "delete", "kind": "route", "name": "page"}])).await;
        assert!(!follow(&mut set).await, "a route that this one serves no more");
        apply("root/house", json!([tenant("a", json!({"gateway": "near"}))])).await;
        assert!(follow(&mut set).await, "a tenant between the two has it");
        apply("root/house/a/b", route(json!({}))).await;
        assert!(follow(&mut set).await, "and serves the route again");
        assert_eq!(sent(&mut set), [(id, "192.0.2.7".to_owned())]);
    }

    /// A gateway is sent the names that it serves, with the keys of those names and no other, and never
    /// a route that it would serve to more than the route lets in.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_gateway_is_sent_what_it_serves_and_no_other_key() {
        // A store can have what a release before this one took.
        let mut seed: Json = serde_json::from_str(include_str!("../../../../seed/kinds.json")).expect("the seed");
        seed["not_built"] = json!([]);
        let r = Rig::of("served", ng_kinds::parse_seed(&seed.to_string()).expect("a seed")).await;
        let (one, two) = (r.node("one", 2 << 30, json!(["sign-in"])).await, r.node("two", 2 << 30, json!(["sign-in"])).await);
        let put = |kind: &str, name: &str, fields: Json| json!({"op": "put", "kind": kind, "name": name, "fields": fields});
        r.apply(json!([
            put("domain", "home", json!({"domain": "home.internal", "certificates": "cluster"})),
            put("domain", "example", json!({"domain": "example.test", "dns": "cloudflare", "credential": "zone"})),
            put("gateway", "near", json!({"node": "one", "address": "192.0.2.7", "sign_in_host": "login.home.internal"})),
            put("gateway", "far", json!({"node": "two", "address": "192.0.2.8"})),
            workload("page", json!({"memory": "64Gi"})),
        ])).await;
        r.secret("client", "aGVsZA==", 1).await;
        const ISSUER: &str = "https://id.example.test";
        let provider = |name: &str, issuer: &str, client: &str| put("identity_provider", name, json!({"issuer": issuer, "client_id": client, "client_secret": "client", "client_secret_field": "password"}));
        r.apply(json!([provider("house", ISSUER, "gateway")])).await;
        for (name, host, more) in [
            ("page", "page.home.internal", json!({"who": "public"})),
            ("wiki", "wiki.home.internal", json!({})),
            ("groups", "groups.home.internal", json!({"who": "signed-in", "groups": ["friends"]})),
            ("shop", "shop.example.test", json!({"who": "public"})),
        ] {
            let mut f = fields(json!({"host": host, "to": "page", "port": 80, "gateway": "near", "certificate": if host.ends_with("internal") { "cluster" } else { "shared" }}));
            f.extend(fields(more));
            r.apply(json!([put("route", name, Json::Object(f))])).await;
        }
        let id = async |kind: &str, name: &str| r.seen(kind, name).await.id;
        let (near, far) = (id("gateway", "near").await, id("gateway", "far").await);
        let (page, wiki, groups) = (id("route", "page").await, id("route", "wiki").await, id("route", "groups").await);
        let all = |set: &Set| set.hashes().into_keys().collect::<BTreeSet<_>>();
        let follow = async |set: &mut Set| r.control.read(|look| set.follow(look, r.control.wall())).await.expect("a read");
        let (mut first, mut second) = (r.set(one).await, r.set(two).await);
        assert_eq!(all(&first), BTreeSet::from([ItemId::Gateway(near)]), "nothing is served before it has a certificate");

        let own = |name: &str, make| vec![Own { name: name.into(), field: "key".into(), make, used: Vec::new() }];
        let certificate = r.control.fresh().expect("an identity");
        let row = fields(json!({"domain": "home", "key_secret": "tls-home", "key_version": {"own": "tls-home"}}));
        r.decide("certificates", vec![DecisionRow::Insert { id: certificate, kind: "certificate".into(), name: "home".into(), about: None, fields: row }], own("tls-home", Make::SigningKey)).await;
        let key = r.secrets.delivered(id("secret", "tls-home").await, 1).expect("the key").into_iter().find(|f| f.name == "key").expect("the key").value;
        let authority = RouteAuthority::new(&RouteKey::new(&RootKey::parse(&"5a".repeat(32)).expect("a root key")).expect("a key"), "home.internal", None).expect("an authority");
        let names = ["home.internal", "*.home.internal"];
        let chain = authority.issue(&names, &public_half(key.expose()).expect("a key"), 0, i64::from(u32::MAX) * 1000).expect("issued").chain;
        let text: String = chain.iter().map(|der| pem(der)).collect();
        r.write("certificates", DecisionRow::Update { id: certificate, prev: 1, fields: fields(json!({"names": names, "chain": text})) }).await;
        assert!(follow(&mut first).await && follow(&mut second).await);
        let served = BTreeSet::from([ItemId::Gateway(near), ItemId::Route(page), ItemId::Route(wiki), ItemId::Route(groups), ItemId::Certificate(certificate)]);
        assert_eq!(all(&first), served, "{:?}", first.left_out());
        assert_eq!(all(&second), BTreeSet::from([ItemId::Gateway(far)]), "it serves no name of the domain");

        r.decide("sign-in", Vec::new(), own(SIGN_IN_KEY, Make::Bytes32)).await;
        assert!(follow(&mut first).await && !follow(&mut second).await);
        assert_eq!(all(&first), &served | &BTreeSet::from([ItemId::SignIn(near)]));
        let ann = id("actor", "ann").await;
        let kept = r.secrets.delivered(id("secret", SIGN_IN_KEY).await, 1).expect("the key").into_iter().find(|f| f.name == "key").expect("the key").value;
        let (mut whom, mut signs) = (BTreeMap::new(), Vec::new());
        for item in first.take_items().into_iter().chain(second.take_items()) {
            match item {
                Item::Route(r) => drop(whom.insert(r.id, r.who)),
                Item::Certificate(c) => assert!(c.chain.len() == 2 && c.key.expose() == key.expose()),
                Item::Gateway(g) => assert_eq!(g.root.expect("the root").as_slice(), chain[1]),
                Item::SignIn(by) => signs.extend(by.keys),
                Item::Instance(_) | Item::Volume(_) | Item::SecretVersion(_) | Item::LiveSignIn(_) | Item::Call(_) | Item::Backup(_) => {}
            }
        }
        // Whoever takes a gateway's process has a key that is good for that gateway alone.
        let other = gateways::key_of(far, kept.expose()).expect("a key");
        assert_eq!(signs.len(), 1);
        assert!(signs[0].key.expose() != kept.expose() && signs[0].key.expose() != other.expose() && other.expose() != kept.expose());
        assert_eq!(whom, BTreeMap::from([(page, Who::Public), (wiki, Who::Members(vec![ann])), (groups, Who::Groups(vec!["friends".into()]))]));
        let (shop, why) = (id("route", "shop").await, first.left_out());
        assert!(why.iter().any(|l| l.object == shop && l.why.contains("no certificate is issued for example.test")), "{why:?}");

        // Whom the provider vouched for is no person of the store, though it calls them ann. They go
        // with the provider, or once it is another.
        let vouch = async |provider: &str| {
            let who = Vouch { provider: id("identity_provider", provider).await, issuer: ISSUER.into(), subject: "7".into(), name: "ann".into(), groups: vec!["friends".into()] };
            r.admission.sign_in_by(who, &Mutex::default()).await.expect("signed in")
        };
        let vouched = vouch("house").await;
        assert!(follow(&mut first).await && !follow(&mut second).await);
        let Some(Item::LiveSignIn(live)) = first.take_items().pop() else { panic!("the sign-in is not sent") };
        assert_eq!((live.id, live.person, live.name.as_str(), live.code.is_none()), (vouched, None, "ann", true));
        let lets_in = |route: &Id| whom[route].lets_in(Some(&live));
        assert_eq!((lets_in(&page), lets_in(&wiki), lets_in(&groups)), (true, false, true));
        let with = |more: &[ItemId]| &(&served | &BTreeSet::from([ItemId::SignIn(near)])) | &more.iter().copied().collect();
        r.apply(json!([provider("house", ISSUER, "gateways")])).await;
        assert!(follow(&mut first).await);
        assert_eq!(all(&first), with(&[ItemId::LiveSignIn(vouched)]), "an edit that keeps the issuer");
        r.apply(json!([{"op": "delete", "kind": "identity_provider", "name": "house"}, provider("home", ISSUER, "gateways")])).await;
        assert!(follow(&mut first).await);
        assert_eq!(all(&first), with(&[]), "another provider in its place, with the same issuer");
        let vouched = vouch("home").await;
        assert!(follow(&mut first).await);
        assert_eq!(all(&first), with(&[ItemId::LiveSignIn(vouched)]));
        r.apply(json!([provider("home", "https://other.example.test", "gateways")])).await;
        assert!(follow(&mut first).await);
        assert_eq!(all(&first), with(&[]));

        // The node cannot sign anyone in any more, so what is not public is not sent to it.
        let f = r.seen("node_facts", "one").await;
        r.write("sessions", DecisionRow::Update { id: f.id, prev: f.rev, fields: fields(json!({"delivers": []})) }).await;
        assert!(follow(&mut first).await);
        assert_eq!(all(&first), BTreeSet::from([ItemId::Gateway(near), ItemId::Route(page), ItemId::Certificate(certificate)]));

        // A route that goes to another gateway, or is deleted, refers to this one no more. The gateway
        // that served it is told all the same, or it would go on.
        r.apply(json!([put("route", "page", json!({"host": "page.home.internal", "to": "page", "port": 80, "gateway": "far", "certificate": "cluster", "who": "public"}))])).await;
        assert!(follow(&mut first).await && follow(&mut second).await);
        assert_eq!(all(&first), BTreeSet::from([ItemId::Gateway(near)]));
        assert_eq!(all(&second), BTreeSet::from([ItemId::Gateway(far), ItemId::Route(page), ItemId::Certificate(certificate)]));
        r.apply(json!([{"op": "delete", "kind": "route", "name": "page"}])).await;
        assert!(follow(&mut second).await);
        assert_eq!(all(&second), BTreeSet::from([ItemId::Gateway(far)]));
    }

    /// The name of a domain that lies below another is in the certificates of both. One that has ended
    /// is served only while there is no other.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_certificate_that_has_ended_gives_way() {
        let r = Rig::new("ended").await;
        let mut of = BTreeMap::new();
        for (name, domain) in [("above", "home.test"), ("below", "in.home.test")] {
            r.apply(json!([{"op": "put", "kind": "domain", "name": name, "fields": {"domain": domain, "certificates": "none"}}])).await;
            let row = json!({"domain": name, "key_secret": format!("tls-{name}"), "key_version": {"own": format!("tls-{name}")}, "names": [domain, format!("*.{domain}")], "chain": "x", "not_after": "2099-01-01T00:00:00Z"});
            let id = r.control.fresh().expect("an identity");
            let own = Own { name: format!("tls-{name}"), field: "key".into(), make: Make::SigningKey, used: Vec::new() };
            r.decide("certificates", vec![DecisionRow::Insert { id, kind: "certificate".into(), name: name.into(), about: None, fields: fields(row) }], vec![own]).await;
            of.insert(name, id);
        }
        let covering = async |host: &str| r.control.read(|look| domains::Domains::read(look, &mut Made::default())?.covering(host)).await;
        assert_eq!(covering("in.home.test").await, Ok(of["below"]), "the closest");
        let ends = async |name: &str, prev, at: &str| r.write("certificates", DecisionRow::Update { id: of[name], prev, fields: fields(json!({"not_after": at})) }).await;
        ends("below", 1, "2020-01-01T00:00:00Z").await;
        assert_eq!(covering("in.home.test").await, Ok(of["above"]));
        assert_eq!(covering("a.in.home.test").await, Ok(of["below"]), "no other is for it");
        ends("above", 1, "2020-01-01T00:00:00Z").await;
        assert_eq!(covering("in.home.test").await, Ok(of["below"]));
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
        let follow = async |set: &mut Set| r.control.read(|look| set.follow(look, r.control.wall())).await.expect("a read");
        r.apply(json!([workload("another", json!({"memory": "64Gi"}))])).await;
        assert!(!follow(&mut set).await, "a name it does not wait for");
        r.apply(json!([workload("callee", json!({"memory": "64Gi"}))])).await;
        assert!(follow(&mut set).await, "the name it waits for");
        let callee = r.seen("workload", "callee").await.id;
        assert!(set.hashes().contains_key(&ItemId::Call { caller: caller.id, callee }), "{:?}", set.hashes());
    }
}
