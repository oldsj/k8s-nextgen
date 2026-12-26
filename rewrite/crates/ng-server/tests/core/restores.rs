//! What a changeset may do to the volumes of an application that comes back from a run of backups, or from
//! the copies that were set aside: the rules that keep its data, by admission's own functions.

use crate::rig::{Rig, put, seed_file};
use crate::{MIB, about, code, fields, id, new, node};
use ng_admission::DecisionRow;
use ng_authz::{id_text, rev_text};
use ng_memstore::MemStore;
use ng_model::{Id, Row};
use serde_json::{Value as Json, json};

const NODE_FACTS: u8 = 200;
const RUN: &str = "20261225-192600-ab12cd34";
const LATER: &str = "20261225-202600-ab12cd34";

/// The volumes `data` and `files` on a node that makes them from backups, with a workload each, and two
/// runs of both.
async fn restorable(name: &str) -> Rig<MemStore> {
    let mut seed = seed_file();
    seed["must_resolve"].as_array_mut().expect("rules").retain(|r| r["kind"] != "backup_target");
    let r = new(name, seed).await;
    let n1 = node(&r, "n1", json!({})).await;
    says(&r, &n1, &["volumes", "restores"], 4096).await;
    r.apply("root", json!([put("backup_target", "default", json!({"address": "https://target.test", "credential": "login"}))])).await;
    r.apply("root", json!([volume("data", json!({})), volume("files", json!({})), workload("db", "data", json!({})), workload("web", "files", json!({}))])).await;
    for (n, name) in ["data", "files"].into_iter().enumerate() {
        placed(&r, 10 + u8::try_from(n).expect("a small number"), name).await;
    }
    run(&r, 20, RUN, &[("data", "good"), ("files", "good"), ("spoilt", "failed")]).await;
    run(&r, 21, LATER, &[("data", "good"), ("files", "good")]).await;
    r
}

/// What the node says of itself: what it delivers, and the MiB that its group may take.
async fn says(r: &Rig<MemStore>, n1: &Row, delivers: &[&str], free: i64) {
    let given = fields(json!({"node": n1.name, "arch": "arm64", "kernel": "k", "bundle": 0, "runtime": "r", "runtime_id": "r", "cpus": 4, "delivers": delivers,
        "group": {"used": 0, "free": free * MIB}, "memory": {"offered": 4096 * MIB, "kept": 0}, "disk": {"used": 0, "free": 1}}));
    let row = DecisionRow::Insert { id: id(NODE_FACTS), kind: "node_facts".into(), name: n1.name.clone(), about: None, fields: given };
    r.admission.decide(&about(r, "sessions", n1, vec![row]).await).await.expect("the node's facts");
}

/// The node says so now.
async fn changes(r: &Rig<MemStore>, more: Json) {
    let (n1, now) = (r.row("root", "node", "n1").await, r.row("root", "node_facts", "n1").await);
    let row = DecisionRow::Update { id: now.id, prev: now.rev, fields: fields(more) };
    r.admission.decide(&about(r, "sessions", &n1, vec![row]).await).await.expect("the node's facts");
}

/// A volume is on the node and made, as the controller writes it.
async fn placed(r: &Rig<MemStore>, n: u8, name: &str) {
    let v = r.row("root", "volume", name).await;
    let row = DecisionRow::Insert { id: id(n), kind: "volume_node".into(), name: format!("{name}/{n}"), about: None, fields: fields(json!({"volume": name, "node": "n1"})) };
    r.admission.decide(&about(r, "instances", &v, vec![row]).await).await.expect("its place");
    becomes(r, n, name, json!({"contents": "existing"})).await;
}

async fn becomes(r: &Rig<MemStore>, n: u8, name: &str, more: Json) {
    let (v, at) = (r.row("root", "volume", name).await, r.row("root", "volume_node", &format!("{name}/{n}")).await);
    let row = DecisionRow::Update { id: at.id, prev: at.rev, fields: fields(more) };
    r.admission.decide(&about(r, "instances", &v, vec![row]).await).await.expect("its place");
}

async fn run(r: &Rig<MemStore>, n: u8, name: &str, members: &[(&str, &str)]) {
    let (lead, n1) = (r.row("root", "volume", "data").await, r.row("root", "node", "n1").await);
    let backup = |ended: &str| if ended == "good" { "ab".repeat(32) } else { String::new() };
    let members: Vec<Json> = members.iter().map(|(name, ended)| json!({"volume": id_text(lead.id), "name": name, "revision": "r1", "ended": ended, "backup": backup(ended)})).collect();
    let given = fields(json!({"node_id": id_text(n1.id), "node_name": "n1", "ordered_at": 1, "ordered_ms": 1, "state": "good", "members": members}));
    let row = DecisionRow::Insert { id: id(n), kind: "backup_run".into(), name: name.into(), about: None, fields: given };
    r.admission.decide(&about(r, "backups", &lead, vec![row]).await).await.expect("the run");
}

fn volume(name: &str, more: Json) -> Json {
    let mut f = fields(json!({"class": "pinned", "size": "1Gi"}));
    f.extend(fields(more));
    put("volume", name, f.into())
}

fn workload(name: &str, mounts: &str, more: Json) -> Json {
    let mut f = fields(json!({"image": "example.test/page:1", "mounts": [{"volume": mounts, "path": "/data"}]}));
    f.extend(fields(more));
    put("workload", name, f.into())
}

fn held(name: &str, mounts: &str) -> Json {
    workload(name, mounts, json!({"hold": "recovering"}))
}

/// The same volume from a run, in place of the one that was read.
fn replace(was: &Row, from: Json) -> Json {
    let mut change = volume(&was.name, from);
    (change["op"], change["made_from"]) = (json!("replace"), json!({"id": id_text(was.id), "rev": rev_text(was.rev)}));
    change
}

async fn refused(r: &Rig<MemStore>, changes: Json) -> Vec<String> {
    r.refused(&r.token, "root", changes).await.0
}

/// The identity that a workload's mount refers to.
async fn mounted(r: &Rig<MemStore>, name: &str) -> Option<Id> {
    use ng_storeapi::Reader;
    let w = r.row("root", "workload", name).await;
    r.reader().await.refs_from(w.id).expect("a read").into_iter().find(|x| x.r.name == "data" || x.r.name == "files").and_then(|x| x.r.target)
}

/// A volume is made from a run once, on the node of that run and only if it can be there.
#[tokio::test(flavor = "multi_thread")]
async fn what_a_volume_is_made_from_is_given_once() {
    let r = restorable("made-from").await;
    // A run that is not there, that has no such volume, or no good backup of it.
    for (name, from) in [("data2", RUN), ("spoilt", RUN), ("data", "20261225-192600-ffffffff")] {
        let was = r.row("root", "volume", "data").await;
        let of = if name == "data" { json!([replace(&was, json!({"from_backup": from})), held("db", "data")]) } else { json!([volume(name, json!({"from_backup": from}))]) };
        assert_eq!(refused(&r, of).await, ["P0104"], "{name}");
    }
    let was = r.row("root", "volume", "data").await;
    let restore = |more: Json| {
        let mut from = fields(json!({"from_backup": RUN}));
        from.extend(fields(more));
        json!([replace(&was, from.into()), held("db", "data")])
    };
    assert_eq!(refused(&r, restore(json!({"from_node": id_text(id(1))}))).await, ["P0544"]);
    assert_eq!(refused(&r, restore(json!({"backup": "off"}))).await, ["P0525"]);
    // The node says that it cannot, or has no room for it beside the one that is there.
    changes(&r, json!({"delivers": ["volumes"]})).await;
    assert_eq!(refused(&r, restore(json!({}))).await, ["P0531"]);
    changes(&r, json!({"delivers": ["volumes", "restores"], "group": {"used": 0, "free": 2500 * MIB}})).await;
    assert_eq!(refused(&r, restore(json!({}))).await, ["P0531"]);
    changes(&r, json!({"group": {"used": 0, "free": 4096 * MIB}})).await;

    r.apply("root", restore(json!({}))).await;
    let made = r.row("root", "volume", "data").await;
    // The declaration without it changes nothing, and another run is refused.
    assert_eq!(r.apply("root", json!([volume("data", json!({}))])).await["unchanged"], true);
    assert_eq!(r.apply("root", json!([volume("data", json!({"from_backup": RUN}))])).await["unchanged"], true);
    assert_eq!(refused(&r, json!([volume("data", json!({"from_backup": LATER}))])).await, ["P0104"]);
    assert_eq!(refused(&r, json!([replace(&made, json!({"from_backup": LATER})), held("db", "data")])).await, ["R0309"]);
    // An empty one in its place gives that up, and then another begins, also before the empty one is made.
    r.apply("root", json!([replace(&made, json!({})), held("db", "data")])).await;
    let none = r.row("root", "volume", "data").await;
    r.apply("root", json!([replace(&none, json!({"from_backup": LATER})), held("db", "data")])).await;
    let made = r.row("root", "volume", "data").await;
    // Once it is lost and that is given up, it begins empty and comes from nothing any more.
    placed(&r, 12, "data").await;
    becomes(&r, 12, "data", json!({"state": "lost"})).await;
    r.apply("root", json!([volume("data", json!({"from_backup": LATER, "replacements": 1}))])).await;
    let from = |row: &Row| row.fields.values().filter(|v| String::from_utf8_lossy(&v.0).contains(LATER)).count();
    assert_eq!((from(&made), from(&r.row("root", "volume", "data").await)), (1, 0));
}

/// A replace is of the object that was read or of nothing, and everything that refers to it refers to
/// the new one in the same entry.
#[tokio::test(flavor = "multi_thread")]
async fn a_replace_is_of_the_object_that_was_read() {
    let r = restorable("replace").await;
    let (data, files) = (r.row("root", "volume", "data").await, r.row("root", "volume", "files").await);
    let both = |run: &str| json!([replace(&data, json!({"from_backup": run})), replace(&files, json!({"from_backup": run})), held("db", "data"), held("web", "files")]);
    let mut of_none = both(RUN);
    of_none[0].as_object_mut().expect("a change").remove("made_from");
    assert_eq!(refused(&r, of_none).await, ["P0203"]);
    assert_eq!(refused(&r, json!([replace(&data, json!({"from_backup": RUN}))])).await, ["P0301"]);
    let db = r.row("root", "workload", "db").await;
    let mut of_a_workload = workload("db", "data", json!({}));
    (of_a_workload["op"], of_a_workload["made_from"]) = (json!("replace"), json!({"id": id_text(db.id), "rev": rev_text(db.rev)}));
    assert_eq!(refused(&r, json!([of_a_workload])).await, ["P0203"]);

    // One of them is held already, so nothing of it changes but what it refers to.
    r.apply("root", json!([held("web", "files")])).await;
    r.apply("root", both(RUN)).await;
    let now = (r.row("root", "volume", "data").await.id, r.row("root", "volume", "files").await.id);
    assert!(now.0 != data.id && now.1 != files.id);
    assert_eq!((mounted(&r, "db").await, mounted(&r, "web").await), (Some(now.0), Some(now.1)));
    // Another restore that was made from the state before is of volumes that are gone.
    assert_eq!(refused(&r, both(LATER)).await, ["P0529", "P0529"]);
    assert_eq!(r.row("root", "volume", "data").await.id, now.0);
}

/// Nothing starts beside a volume that is not whole, and no hold goes in silence.
#[tokio::test(flavor = "multi_thread")]
async fn a_hold_stays_until_every_volume_is_whole() {
    let r = restorable("holds").await;
    let (data, files) = (r.row("root", "volume", "data").await, r.row("root", "volume", "files").await);
    let restore = |web: Json| json!([replace(&data, json!({"from_backup": RUN})), replace(&files, json!({"from_backup": RUN})), held("db", "data"), web]);
    assert_eq!(refused(&r, restore(workload("web", "files", json!({})))).await, ["P0530"]);
    r.apply("root", restore(held("web", "files"))).await;
    let lift = |name: &str, mounts: &str| json!([workload(name, mounts, json!({"hold": "none"}))]);
    assert_eq!(refused(&r, lift("db", "data")).await, ["P0530"]);
    placed(&r, 12, "data").await;
    // Its own volume is whole, and the other one is not.
    assert_eq!(refused(&r, lift("db", "data")).await, ["P0530"]);
    placed(&r, 13, "files").await;
    assert_eq!(refused(&r, json!([workload("db", "data", json!({}))])).await, ["P0523"]);
    r.apply("root", lift("db", "data")).await;
    r.apply("root", lift("web", "files")).await;
}

/// A run that a live volume names stays, with what the volume was made from.
#[tokio::test(flavor = "multi_thread")]
async fn a_run_that_a_volume_names_is_not_removed() {
    let r = restorable("run-stays").await;
    let was = r.row("root", "volume", "data").await;
    r.apply("root", json!([replace(&was, json!({"from_backup": RUN})), held("db", "data")])).await;
    let data = r.row("root", "volume", "data").await;
    for (name, ends) in [(RUN, false), (LATER, true)] {
        let of = r.row("root", "backup_run", name).await;
        let got = code(r.admission.decide(&about(&r, "backups", &data, vec![DecisionRow::End { id: of.id, prev: of.rev }]).await).await);
        assert_eq!(got.starts_with("written"), ends, "{name}: {got}");
    }
}

/// The volume as it is once it is deleted.
fn ended(was: Row) -> Row {
    Row { rev: was.rev + 1, ..was }
}

/// A copy becomes one volume, of its own name and size and in its own tenant, and is named by the identity
/// that it had. One whose end is decided becomes none, and none ends while a volume is being made of one.
#[tokio::test(flavor = "multi_thread")]
async fn a_copy_becomes_one_volume() {
    let r = restorable("copies").await;
    r.apply("root", json!([put("tenant", "other", json!({}))])).await;
    let was = r.row("root", "volume", "data").await;
    r.apply("root", json!([replace(&was, json!({"from_backup": RUN})), held("db", "data")])).await;
    let restored = r.row("root", "volume", "data").await;
    let was = ended(was);
    let of = |copy: &Row| json!({"from_copy": id_text(copy.id)});
    let undo = |now: &Row, more: Json| {
        let mut from = fields(of(&was));
        from.extend(fields(more));
        json!([replace(now, from.into()), held("db", "data")])
    };
    // Its node has not said that it is aside yet.
    assert_eq!(refused(&r, undo(&restored, json!({}))).await, ["P0104"]);
    let was_becomes = async |more: Json| {
        let at = r.row("root", "volume_node", "data/10").await;
        let row = DecisionRow::Update { id: at.id, prev: at.rev, fields: fields(more) };
        code(r.admission.decide(&about(&r, "instances", &was, vec![row]).await).await)
    };
    assert!(was_becomes(json!({"state": "aside", "due_ms": 900})).await.starts_with("written"));

    // By its identity, its name, its size and its tenant.
    for more in [json!({"from_copy": id_text(id(99))}), json!({"from_copy": id_text(restored.id)}), json!({"from_copy": "data"}), json!({"size": "2Gi"}), json!({"from_backup": RUN})] {
        assert_eq!(refused(&r, undo(&restored, more.clone())).await, ["P0104"], "{more}");
    }
    assert_eq!(refused(&r, json!([volume("data2", of(&was))])).await, ["P0104"]);
    assert_eq!(r.refused(&r.token, "root/other", json!([volume("data", of(&was))])).await.0, ["P0104"]);

    // The restore that replaced it is not over, and is given up for it. The group is full, and nothing is
    // copied. Before the workload is held, or let go, nothing is.
    changes(&r, json!({"group": {"used": 4096 * MIB, "free": 0}})).await;
    assert_eq!(refused(&r, json!([replace(&restored, of(&was)), workload("db", "data", json!({"hold": "none"}))])).await, ["P0530"]);
    r.apply("root", undo(&restored, json!({}))).await;
    let back = r.row("root", "volume", "data").await;
    assert_eq!(refused(&r, json!([workload("db", "data", json!({"hold": "none"}))])).await, ["P0530"]);
    // It is that one's, and no other's. No copy of the tenant goes now, whoever decides that.
    assert!(refused(&r, undo(&back, json!({}))).await.contains(&"P0104".to_owned()));
    assert_eq!(refused(&r, json!([replace(&back, json!({"from_backup": RUN})), held("db", "data")])).await[0], "R0309");
    assert_eq!(was_becomes(json!({"state": "removing"})).await, "D0101");
    // It has its place in the full group.
    placed(&r, 12, "data").await;
    r.apply("root", json!([workload("db", "data", json!({"hold": "none"}))])).await;

    // Also once that one is deleted, for as long as its node may have something of it.
    r.apply("root", json!([replace(&back, json!({})), held("db", "data")])).await;
    let empty = r.row("root", "volume", "data").await;
    assert_eq!(refused(&r, undo(&empty, json!({}))).await, ["P0104"]);
}

/// The end of a copy that is decided is not taken back by an undo.
#[tokio::test(flavor = "multi_thread")]
async fn a_copy_that_is_to_go_becomes_no_volume() {
    let r = restorable("copy-goes").await;
    let was = r.row("root", "volume", "data").await;
    r.apply("root", json!([replace(&was, json!({})), held("db", "data")])).await;
    let was = ended(was);
    for state in ["aside", "removing"] {
        let at = r.row("root", "volume_node", "data/10").await;
        let row = DecisionRow::Update { id: at.id, prev: at.rev, fields: fields(json!({"state": state})) };
        r.admission.decide(&about(&r, "instances", &was, vec![row]).await).await.expect("its place");
    }
    let empty = r.row("root", "volume", "data").await;
    assert_eq!(refused(&r, json!([replace(&empty, json!({"from_copy": id_text(was.id)})), held("db", "data")])).await, ["P0104"]);
}
