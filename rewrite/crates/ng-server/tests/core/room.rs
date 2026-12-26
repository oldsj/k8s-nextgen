//! What a node and a tenant are charged for what may still run, and where work goes: the controllers
//! of this release on nodes that say what they are told to.

use crate::rig::{Rig, folder, put, rig, seed_file, seed_of};
use crate::{MIB, about, code, fields, placement};
use ng_control::{Clocks, Control, DecisionRow, Seen, Watched, controllers, id_text};
use ng_memstore::MemStore;
use ng_model::{Gen, Id};
use ng_nodeproto::v1::{ExecId, ExecState, Fault, Phase, Reason, Report, SessionNo, VolumePhase, VolumeState};
use ng_storeapi::Reader;
use serde_json::{Value as Json, json};
use std::sync::Arc;
use std::time::Duration;

const SESSION: SessionNo = SessionNo { generation: Gen(1), term: 1, count: 1 };

struct Cluster {
    rig: Rig<Watched<MemStore>>,
    control: Control,
}

fn workload(name: &str, memory: &str, more: Json) -> Json {
    let mut f = fields(json!({"image": "example.test/page:1", "memory": memory}));
    f.extend(fields(more));
    put("workload", name, f.into())
}

impl Cluster {
    async fn new(name: &str) -> Cluster {
        let rig = rig(Arc::new(Watched::new(Arc::new(MemStore::new()))), &folder(name), seed_of(&seed_file())).await;
        let control = Control::new(Arc::clone(&rig.store), rig.admission.clone(), controllers(), Vec::new(), Clocks::default()).await.expect("the runtime");
        tokio::spawn(control.clone().run());
        Cluster { rig, control }
    }

    /// A node that has joined, and is heard. It has this much to give.
    async fn node(&self, name: &str, mib: i64) -> Id {
        self.rig.apply("root", json!([put("node", name, json!({"actor": "00000000-0000-7000-8000-000000000001"}))])).await;
        let node = self.rig.row("root", "node", name).await;
        let session = json!({"node": name, "incarnation": "00000000-0000-7000-8000-000000000002", "key": "k"});
        let facts = json!({"node": name, "arch": "arm64", "kernel": "k", "bundle": 0, "runtime": "r", "runtime_id": "r", "cpus": 4, "classes": ["sandbox"], "delivers": ["volumes"],
            "group": {"used": 0, "free": 4096 * MIB}, "memory": {"offered": mib * MIB, "kept": 512 * MIB}, "disk": {"used": 0, "free": 1}});
        let row = |kind: &str, given| DecisionRow::Insert { id: self.control.fresh().expect("an identity"), kind: kind.into(), name: name.into(), about: None, fields: fields(given) };
        let d = about(&self.rig, "sessions", &node, vec![row("node_session", session), row("node_facts", facts)]).await;
        self.rig.admission.decide(&d).await.expect("its session and its facts");
        self.says(node.id, &[]).await;
        node.id
    }

    /// The node has applied what the store asks of it by now, and has an execution of each of these
    /// generations of instances.
    async fn says(&self, node: Id, has: &[(&Seen, u8)]) {
        self.says_too(node, has, Vec::new()).await;
    }

    /// The same, with how volumes stand there.
    async fn says_too(&self, node: Id, has: &[(&Seen, u8)], volumes: Vec<VolumeState>) {
        let one = |(i, generation): &(&Seen, u8)| {
            let mut id = i.id;
            id.0[0] = *generation;
            ExecState { id: ExecId(id), instance: i.id, generation: u64::from(*generation), image: None, runtime: None, for_ms: 0, phase: Phase::Fetching }
        };
        let executions = has.iter().map(one).collect();
        let at = self.rig.reader().await.point().index;
        self.control.heard(node, Report { session: SESSION, seq: 1, applied: None, executions, volumes, gateways: Vec::new(), signed_out: Vec::new(), backups: Vec::new(), facts: None });
        self.control.matches(node, SESSION, at);
    }

    /// The live row of a decision kind that is about a workload, once this is so of it.
    async fn soon(&self, tenant: &str, name: &str, kind: &str, holds: impl Fn(&Seen) -> bool) -> Seen {
        self.soon_of(self.rig.row(tenant, "workload", name).await.id, kind, holds).await
    }

    /// The same of a workload that may be deleted.
    async fn soon_of(&self, workload: Id, kind: &str, holds: impl Fn(&Seen) -> bool) -> Seen {
        for _ in 0..100 {
            if let Some(row) = self.of(workload, kind).await.filter(&holds) {
                return row;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        panic!("{kind} of {}: {:?}", id_text(workload), self.of(workload, kind).await);
    }

    async fn of(&self, workload: Id, kind: &str) -> Option<Seen> {
        self.control.read(|look| look.every(kind)).await.expect("a read").into_iter().find(|row| row.target == Some(workload))
    }

    /// A workload that stays on no node, for as long as a decision would take many times over.
    async fn waits(&self, tenant: &str, name: &str) {
        let of = self.rig.row(tenant, "workload", name).await.id;
        tokio::time::sleep(Duration::from_millis(300)).await;
        assert!(self.of(of, "instance").await.is_none(), "{name} is placed");
    }
}

/// The large one runs on while the smaller one that takes its place cannot start, and while it is
/// being stopped. Nothing else is given its memory until its node says that it is over: neither by its
/// tenant's quota, nor to another tenant on the node.
#[tokio::test(flavor = "multi_thread")]
async fn what_may_still_run_is_charged_to_its_node_and_its_tenant() {
    let c = Cluster::new("still-runs").await;
    // Room for one of 1 GiB and little more.
    let one = c.node("one", 1400).await;
    c.rig.apply("root", json!(["amber", "birch"].map(|t| put("tenant", t, json!({"memory": "1200Mi"}))))).await;
    c.rig.apply("root/amber", json!([workload("large", "1Gi", json!({}))])).await;
    let large = c.soon("root/amber", "large", "instance", |_| true).await;
    c.says(one, &[(&large, 1)]).await;

    let more = || json!([workload("more", "800Mi", json!({}))]);
    let full = async || {
        assert_eq!(c.rig.refused(&c.rig.token, "root/amber", more()).await.0, ["Q0201"]);
        c.waits("root/birch", "other").await;
    };
    c.rig.apply("root/birch", json!([workload("other", "800Mi", json!({}))])).await;
    for (generation, memory) in [(2, "128Mi"), (3, "64Mi")] {
        c.rig.apply("root/amber", json!([workload("large", memory, json!({"image": "example.test/nothing:1"}))])).await;
        c.soon("root/amber", "large", "instance", |i| i.int("generation") == i64::from(generation)).await;
        full().await;
        c.says(one, &[(&large, 1), (&large, generation)]).await;
        full().await;
    }
    // Nobody touches the workload again.
    c.says(one, &[(&large, 3)]).await;
    let other = c.soon("root/birch", "other", "instance", |_| true).await;
    let charge = |p: &Seen| p.int("charge") == 136 * MIB;
    c.soon("root/amber", "large", "placement", charge).await;
    c.rig.apply("root/amber", more()).await;

    // One that is deleted is stopped by its node, and has its memory until then.
    c.says(one, &[(&large, 3), (&other, 1)]).await;
    c.rig.apply("root/birch", json!([{"op": "delete", "kind": "workload", "name": "other"}])).await;
    c.waits("root/amber", "more").await;
    assert_eq!(c.rig.refused(&c.rig.token, "root/birch", more()).await.0, ["Q0201"]);
    c.says(one, &[(&large, 3)]).await;
    c.soon("root/amber", "more", "instance", |_| true).await;
    c.rig.apply("root/birch", more()).await;
}

/// Two rules are both in admission and with the controllers, since admission may name no crate of
/// theirs: what a node is charged beside the memory declared, and what an instance that is being
/// stopped is charged. Where one is moved alone, a tenant's quota counts wrong, or admission refuses
/// each placing of a controller that sees room. So each is held to the MiB, on both its sides.
#[tokio::test(flavor = "multi_thread")]
async fn admission_and_the_controllers_charge_the_same() {
    let c = Cluster::new("same-charge").await;
    let one = c.node("one", 1024).await;
    c.rig.apply("root", json!([put("tenant", "amber", json!({"memory": "600Mi"}))])).await;
    c.rig.apply("root/amber", json!([workload("large", "256Mi", json!({}))])).await;
    let large = c.soon("root/amber", "large", "instance", |_| true).await;
    c.says(one, &[(&large, 1)]).await;
    let of = large.target.expect("its workload");
    c.rig.apply("root/amber", json!([{"op": "delete", "kind": "workload", "name": "large"}])).await;
    c.soon_of(of, "instance", |i| i.text("state") == "stopped").await;

    // The quota has it as the 256 MiB that it declared: its charge, less what the controllers add.
    let next = |mib: i64| json!([workload("next", &format!("{mib}Mi"), json!({}))]);
    for (mib, codes) in [(345, json!(["Q0201"])), (344, json!([]))] {
        let body = json!({"tenant": "root/amber", "changeset": {"changes": next(mib)}}).to_string();
        let (_, plan) = c.rig.admission.plan(&c.rig.token, body.as_bytes()).await;
        let refused: Json = plan["rejections"].as_array().expect("a plan").iter().map(|r| r["code"].clone()).collect();
        assert_eq!(refused, codes, "{mib}: {plan}");
    }

    // The node has 696 MiB beside its charge. The controllers see no room for one that takes 697, and
    // admission refuses it; both give 696.
    c.rig.apply("root", next(625)).await;
    c.soon("root", "next", "diagnosis", |d| d.text("code") == "R0120").await;
    let row = c.rig.row("root", "workload", "next").await;
    let decided = c.rig.admission.decide(&about(&c.rig, "instances", &row, vec![placement(10, &row, "one", 625)]).await).await;
    assert_eq!(code(decided), "D0101");
    c.rig.apply("root", next(624)).await;
    let charge = c.soon("root", "next", "placement", |_| true).await.int("charge");
    assert_eq!(charge, 696 * MIB);
}

/// There is no path between nodes, so what is placed goes where the rest is, whatever room another
/// node has. What was on a node that is removed goes on together on another.
#[tokio::test(flavor = "multi_thread")]
async fn all_work_is_on_one_node_until_that_is_removed() {
    let c = Cluster::new("one-node").await;
    c.node("one", 1024).await;
    c.rig.apply("root", json!([workload("db", "256Mi", json!({}))])).await;
    let is_on = |node: &'static str| move |i: &Seen| i.text("state") == "placed" && i.text("node") == node;
    c.soon("root", "db", "instance", is_on("one")).await;
    c.node("two", 8192).await;
    c.rig.apply("root", json!([workload("app", "256Mi", json!({})), workload("wide", "2Gi", json!({}))])).await;
    c.soon("root", "app", "instance", is_on("one")).await;
    c.soon("root", "wide", "diagnosis", |d| d.text("code") == "R0120" && d.value("facts")["lacks"] == r#"["a path between nodes"]"#).await;
    c.waits("root", "wide").await;

    let (status, answer) = c.rig.admission.remove_node(&c.rig.token, "one", "00000000-0000-7000-8000-000000000003".into(), false).await;
    assert_eq!(status, 200, "{answer}");
    for name in ["db", "app", "wide"] {
        c.soon("root", name, "instance", is_on("two")).await;
    }
}

fn volume(name: &str, size: &str) -> Json {
    put("volume", name, json!({"class": "pinned", "size": size, "backup": "off"}))
}

/// A volume that has a place on a node keeps its size: the node may have made it, and the store not
/// have heard. When it turns out not to fit there, one changeset puts another in its place.
#[tokio::test(flavor = "multi_thread")]
async fn a_volume_keeps_its_size_once_it_has_a_place() {
    let c = Cluster::new("volume-size").await;
    let one = c.node("one", 1024).await;
    let db = |volume: &str| workload("db", "128Mi", json!({"mounts": [{"volume": volume, "path": "/data"}]}));
    c.rig.apply("root", json!([volume("data", "4Gi"), db("data")])).await;
    let i = c.soon("root", "db", "instance", |_| true).await;
    let data = c.rig.row("root", "volume", "data").await.id;
    assert_eq!(c.of(data, "volume_node").await.expect("its place").text("contents"), "new");
    for size in ["8Gi", "1Gi"] {
        assert_eq!(c.rig.refused(&c.rig.token, "root", json!([volume("data", size)])).await.0, ["P0525"], "{size}");
    }
    let is = |phase| vec![VolumeState { volume: data, phase }];
    let full = Fault { reason: Reason::VolumeNoRoom { volume: data, need: 4 << 30, free: 2 << 30 }, detail: None };
    c.says_too(one, &[(&i, 1)], is(VolumePhase::Failed(full))).await;

    c.rig.apply("root", json!([volume("small", "1Gi"), db("small"), {"op": "delete", "kind": "volume", "name": "data"}])).await;
    c.says_too(one, &[(&i, 1)], is(VolumePhase::Gone)).await;
    c.soon("root", "db", "instance", |i| i.int("generation") == 2).await;
    let small = c.rig.row("root", "volume", "small").await.id;
    assert_eq!(c.of(small, "volume_node").await.expect("its place").text("node"), "one");
}

/// How much a node's volume group has free is the root's to know, and so is what follows from it for
/// a volume that is to be deleted.
#[tokio::test(flavor = "multi_thread")]
async fn a_tenant_is_not_told_that_little_is_free() {
    let c = Cluster::new("little-free").await;
    let one = c.node("one", 1024).await;
    c.rig.apply("root", json!([put("tenant", "amber", json!({"memory": "1Gi"}))])).await;
    let bob = ng_authz::add_token(&c.rig.tokens, "bob", "admin", "root/amber", "never", None).expect("a token");
    c.rig.admission.enrol().await.expect("bob enrolled");
    let people = [(c.rig.token.as_str(), "root"), (bob.as_str(), "root/amber")];
    for (token, tenant) in people {
        let app = workload("app", "128Mi", json!({"mounts": [{"volume": "data", "path": "/data"}]}));
        let body = json!({"tenant": tenant, "changeset": {"changes": [volume("data", "1Gi"), app]}}).to_string();
        let (status, answer) = c.rig.admission.apply(token, body.as_bytes()).await;
        assert_eq!(status, 200, "{answer}");
        c.soon(tenant, "app", "instance", |_| true).await;
    }
    let leaves = json!(["workload", "volume"].iter().zip(["app", "data"]).map(|(kind, name)| json!({"op": "delete", "kind": kind, "name": name})).collect::<Vec<_>>());
    let told = async |(token, tenant): (&str, &str)| {
        let body = json!({"tenant": tenant, "changeset": {"changes": leaves}}).to_string();
        let (status, answer) = c.rig.admission.plan(token, body.as_bytes()).await;
        assert_eq!((status, &answer["warnings"][0]["code"]), (200, &json!("W0301")), "{answer}");
        answer["warnings"].clone()
    };
    let [ann, bob] = people;
    let before = (told(ann).await, told(bob).await);
    let node = c.rig.row("root", "node", "one").await;
    let facts = c.rig.row("root", "node_facts", "one").await;
    assert_eq!(node.id, one);
    let less = DecisionRow::Update { id: facts.id, prev: facts.rev, fields: fields(json!({"group": {"used": 4000 * MIB, "free": 96 * MIB}})) };
    c.rig.admission.decide(&about(&c.rig, "sessions", &node, vec![less]).await).await.expect("its facts");
    assert_ne!(told(ann).await, before.0);
    assert_eq!(told(bob).await, before.1);
}
