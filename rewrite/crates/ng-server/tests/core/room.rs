//! What a node and a tenant are charged for what may still run, and where work goes: the controllers
//! of this release on nodes that say what they are told to.

use crate::rig::{Rig, folder, put, rig, seed_file, seed_of};
use crate::{MIB, about, fields};
use ng_control::{Clocks, Control, DecisionRow, Seen, Watched, controllers};
use ng_memstore::MemStore;
use ng_model::{Gen, Id};
use ng_nodeproto::v1::{ExecId, ExecState, Phase, Report, SessionNo};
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
        let facts = json!({"node": name, "arch": "arm64", "kernel": "k", "runtime": "r", "cpus": 4, "classes": ["sandbox"], "delivers": [],
            "memory": {"offered": mib * MIB, "kept": 512 * MIB}, "disk": {"used": 0, "free": 1}});
        let row = |kind: &str, given| DecisionRow::Insert { id: self.control.fresh().expect("an identity"), kind: kind.into(), name: name.into(), about: None, fields: fields(given) };
        let d = about(&self.rig, "sessions", &node, vec![row("node_session", session), row("node_facts", facts)]).await;
        self.rig.admission.decide(&d).await.expect("its session and its facts");
        self.says(node.id, &[]).await;
        node.id
    }

    /// The node has applied what the store asks of it by now, and has an execution of each of these
    /// generations of instances.
    async fn says(&self, node: Id, has: &[(&Seen, u8)]) {
        let one = |(i, generation): &(&Seen, u8)| {
            let mut id = i.id;
            id.0[0] = *generation;
            ExecState { id: ExecId(id), instance: i.id, generation: u64::from(*generation), image: None, for_ms: 0, phase: Phase::Fetching }
        };
        let executions = has.iter().map(one).collect();
        let at = self.rig.reader().await.point().index;
        self.control.heard(node, Report { session: SESSION, seq: 1, applied: None, executions, volumes: Vec::new(), gateways: Vec::new(), signed_out: Vec::new(), facts: None });
        self.control.matches(node, SESSION, at);
    }

    /// The live row of a decision kind that is about a workload, once this is so of it.
    async fn soon(&self, tenant: &str, name: &str, kind: &str, holds: impl Fn(&Seen) -> bool) -> Seen {
        let of = self.rig.row(tenant, "workload", name).await.id;
        for _ in 0..100 {
            if let Some(row) = self.of(of, kind).await.filter(&holds) {
                return row;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        panic!("{kind} of {name}: {:?}", self.of(of, kind).await);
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
