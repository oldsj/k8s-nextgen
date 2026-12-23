//! The core's rules that no request reaches, by admission's own functions on the memory store: a
//! controller's decision, and what a release brings to an older store. `golden` tests the second
//! on disk, with `ngd`. They are here because `ng-admission` may name no store, its tests included
//! (checks/deps.sh).
//!
//! A4's one break is a feature of admission's: with
//! `cargo test -p ng-server --test core --features ng-admission/break-readset` the race test fails.
#![forbid(unsafe_code)]

mod golden;
mod rig;

use ng_admission::{Admission, Decision, DecisionRow, Refused};
use ng_authz::Catalog;
use ng_memstore::MemStore;
use ng_model::{Id, Index, Read, Row};
use ng_storeapi::Reader;
use rig::{Rig, folder, named, put, rig, seed_before, seed_file, seed_of};
use serde_json::{Map, Value as Json, json};
use std::sync::Arc;

const MIB: i64 = 1 << 20;

async fn new(name: &str, seed: Json) -> Rig<MemStore> {
    rig(Arc::new(MemStore::new()), &folder(name), seed_of(&seed)).await
}

fn fields(j: Json) -> Map<String, Json> {
    j.as_object().expect("an object").clone()
}

fn id(n: u8) -> Id {
    Id([0xee, 0, 0, 0, 0, 0, 0x70, 0, 0x80, 0, 0, 0, 0, 0, 0, n])
}

fn read(r: &Row) -> Read {
    Read { id: r.id, rev: r.rev }
}

/// A decision of a controller about an object, that names it as read.
async fn about(r: &Rig<MemStore>, controller: &str, target: &Row, rows: Vec<DecisionRow>) -> Decision {
    Decision {
        controller: controller.into(),
        declared: r.row("root", "controller", controller).await.rev,
        tenant: target.tenant,
        target: Some(target.id),
        reason: "a test".into(),
        read_at: r.reader().await.point().index,
        reads: vec![read(target)],
        rows,
    }
}

fn code(r: Result<Index, Refused>) -> String {
    match r {
        Ok(i) => format!("written at {}", i.0),
        Err(e) => e.code.into(),
    }
}

async fn node(r: &Rig<MemStore>, name: &str, extra: Json) -> Row {
    let mut f = json!({"actor": "00000000-0000-7000-8000-000000000001"});
    f.as_object_mut().expect("fields").extend(fields(extra));
    r.apply("root", json!([put("node", name, f)])).await;
    r.row("root", "node", name).await
}

/// A node's facts: the memory it offers, and what it keeps.
async fn facts(r: &Rig<MemStore>, n: u8, node: &Row, offered: i64, kept: i64) {
    let given = fields(json!({"node": node.name, "arch": "arm64", "kernel": "k", "runtime": "r", "cpus": 4,
        "memory": {"offered": offered, "kept": kept}, "disk": {"used": 0, "free": 1}}));
    let row = DecisionRow::Insert { id: id(n), kind: "node_facts".into(), name: node.name.clone(), fields: given };
    let d = about(r, "sessions", node, vec![row]).await;
    r.admission.decide(&d).await.expect("the node's facts");
}

fn placement(n: u8, workload: &Row, node: &str) -> DecisionRow {
    let given = fields(json!({"instance": "0", "node": node, "generation": 1, "reason": "first", "workload": workload.name}));
    DecisionRow::Insert { id: id(n), kind: "placement".into(), name: format!("{}/0.{n}", workload.name), fields: given }
}

async fn workload(r: &Rig<MemStore>, name: &str, memory: &str) -> Row {
    r.apply("root", json!([put("workload", name, json!({"image": "docker.io/library/busybox:1.37", "memory": memory}))])).await;
    r.row("root", "workload", name).await
}

/// The race of D0101: a workload changes between a controller's read and its decision. The decision
/// names it as read, so it is refused and nothing is written; decided again from the new state it
/// is written. With the read set ignored (`break-readset`) the first one lands.
#[tokio::test(flavor = "multi_thread")]
async fn a_decision_from_an_object_that_changed_is_refused() {
    let r = new("race", seed_file()).await;
    let n = node(&r, "n1", json!({})).await;
    facts(&r, 1, &n, 4096 * MIB, 512 * MIB).await;
    let w = workload(&r, "api", "64Mi").await;
    let mut d = about(&r, "instances", &w, vec![placement(10, &w, "n1")]).await;
    d.reads.push(read(&n));

    let w2 = workload(&r, "api", "128Mi").await;
    let before = r.digest().await;
    assert_eq!(code(r.admission.decide(&d).await), "D0101", "a stale decision was written");
    assert_eq!(r.digest().await, before, "a refused decision wrote something");

    d.reads[0] = read(&w2);
    // An object read as not there, that is there by now, is a change like any other.
    d.reads.push(Read { id: n.id, rev: 0 });
    assert_eq!(code(r.admission.decide(&d).await), "D0101");
    d.reads.pop();
    r.admission.decide(&d).await.expect("the decision from the new state");
    let p = r.row("root", "placement", "api/0.10").await;
    let rd = r.reader().await;
    let c = Catalog::open(&rd).expect("the catalog");
    let (_, def) = c.kind_of(&p).expect("its kind");
    let memory = Catalog::values(&def, &p).into_iter().find(|(_, name, _)| name == "memory").expect("the memory").2;
    assert_eq!(memory, ng_kinds::Value::Int(128 * MIB), "the facts copied are the target's as it is");
}

/// Two placements decided from one state both ask for a node's last room: one is written. A node
/// holds no more than it says it offers, never more than its memory less 512 MiB, unless its object
/// allows more, and one that has said nothing is given nothing.
#[tokio::test(flavor = "multi_thread")]
async fn a_node_is_never_given_more_memory_than_it_has() {
    let r = new("room", seed_file()).await;
    let n = node(&r, "n1", json!({})).await;
    let (a, b) = (workload(&r, "a", "256Mi").await, workload(&r, "b", "256Mi").await);
    let place = async |w: &Row, n: u8| {
        let mut d = about(&r, "instances", w, vec![placement(n, w, "n1")]).await;
        d.reads.push(read(&r.row("root", "node", "n1").await));
        d
    };
    assert_eq!(code(r.admission.decide(&place(&a, 10).await).await), "D0101", "a node that has reported nothing");

    // 1088 MiB in all, so 576 MiB to give though it offers more: two of 256 and 32 MiB fit exactly.
    facts(&r, 1, &n, 1024 * MIB, 64 * MIB).await;
    let c = workload(&r, "c", "32Mi").await;
    let (first, second, third) = (place(&a, 10).await, place(&b, 11).await, place(&c, 12).await);
    r.admission.decide(&first).await.expect("the first");
    r.admission.decide(&second).await.expect("the second, which fits to the byte");
    let before = r.digest().await;
    assert_eq!(code(r.admission.decide(&third).await), "D0101", "a placement past the node's memory was written");
    assert_eq!(r.digest().await, before);

    // The same instance placed again takes no more, when its placement ends in the same decision.
    let old = r.row("root", "placement", "a/0.10").await;
    let again = about(&r, "instances", &a, vec![DecisionRow::End { id: old.id, prev: old.rev }, placement(13, &a, "n1")]).await;
    r.admission.decide(&again).await.expect("a replacement on a full node");

    node(&r, "n1", json!({"memory_overcommit": "1.2"})).await;
    r.admission.decide(&place(&c, 12).await).await.expect("a node a person overcommits");
}

/// A controller writes the kinds it declares, under the declaration that is current, and no row of
/// another's.
#[tokio::test(flavor = "multi_thread")]
async fn a_controller_writes_what_it_declares() {
    let r = new("declared", seed_file()).await;
    let w = workload(&r, "api", "64Mi").await;
    let seen = |code: &str| fields(json!({"changeset": "c", "target": ng_authz::id_text(w.id), "target_rev": "1", "state": code}));
    let row = DecisionRow::Insert { id: id(1), kind: "outcome".into(), name: "api".into(), fields: seen("progressing") };
    assert_eq!(code(r.admission.decide(&about(&r, "instances", &w, vec![row.clone()]).await).await), "D0108");
    let mut d = about(&r, "outcomes", &w, vec![row]).await;
    d.declared += 1;
    assert_eq!(code(r.admission.decide(&d).await), "D0109");
    d.declared -= 1;
    r.admission.decide(&d).await.expect("the outcome");

    // Two controllers declare that they write diagnoses, and neither may touch the other's row.
    let full = fields(json!({"target": ng_authz::id_text(w.id), "target_rev": "1", "code": "R0101", "state": "open"}));
    let open = DecisionRow::Insert { id: id(2), kind: "diagnosis".into(), name: "api/r0101".into(), fields: full };
    r.admission.decide(&about(&r, "diagnoses", &w, vec![open]).await).await.expect("the diagnosis");
    let end = DecisionRow::End { id: id(2), prev: 1 };
    assert_eq!(code(r.admission.decide(&about(&r, "secrets", &w, vec![end.clone()]).await).await), "D0103");
    r.admission.decide(&about(&r, "diagnoses", &w, vec![end]).await).await.expect("its own row");
}

/// A tenant's own objects, one of them made of nothing but defaults, in a store of the release
/// before.
async fn before(name: &str, seed: Json) -> Rig<MemStore> {
    let r = new(name, seed).await;
    node(&r, "n1", json!({})).await;
    r.apply("root", json!([put("tenant", "a", json!({}))])).await;
    r.apply("root/a", json!([put("workload", "api", json!({"image": "docker.io/library/busybox:1.37"}))])).await;
    r
}

/// Opens admission again on a rig's store with another release's seed.
async fn open(r: &Rig<MemStore>, seed: &Json) -> Result<Admission, String> {
    Admission::open_with(Arc::clone(&r.store), Arc::clone(&r.auth), seed_of(seed)).await
}

/// What a store holds of its release: each root kind's definition and each controller's fields.
async fn definitions(r: &Rig<MemStore>) -> Vec<(String, String)> {
    let rd = r.reader().await;
    let c = Catalog::open(&rd).expect("the catalog");
    let page = |k: Id| rd.list(c.root, k, ng_model::Page { after: None, limit: 1000 }).expect("a list").items;
    let mut out: Vec<_> = page(c.kind_kind).iter().map(|k| (k.name.clone(), format!("{:?}", c.def(k).expect("a definition").fields))).collect();
    let ck = c.kind_row(c.root, "controller").expect("a read").expect("the kind");
    out.extend(page(ck.id).iter().map(|d| (format!("controller {}", d.name), format!("{:?}", d.fields))));
    out.sort();
    out
}

/// A release brings its kinds and its controllers' declarations in one entry. The store then holds
/// what a new store of the release holds, each object keeps the values it had, and a start after
/// that writes nothing. Judged first, it says what it brings and writes nothing.
#[tokio::test(flavor = "multi_thread")]
async fn a_finalize_brings_a_store_to_the_release() {
    let r = before("carried", seed_before()).await;
    let was = (r.digest().await, r.reader().await.point());
    assert_eq!(was.1.cluster_version, 0);
    let plan = Admission::judge(&r.reader().await, &seed_of(&seed_file())).expect("a store it may bring forward");
    for line in ["kind node_facts is new", "field memory_overcommit is new", "the default of memory changes from 67108864 to 268435456", "controller records is new", "the declaration of controller instances changes"] {
        assert!(plan.iter().any(|p| p.contains(line)), "{line:?} is not in {plan:#?}");
    }
    assert_eq!((r.digest().await, r.reader().await.point()), was, "judging wrote something");

    open(&r, &seed_file()).await.expect("the release after");
    let now = r.reader().await.point();
    assert_eq!((now.cluster_version, now.change.0), (1, was.1.change.0 + 1), "one entry");
    assert_eq!(definitions(&r).await, definitions(&new("fresh", seed_file()).await).await, "a carried store and a new one differ");
    let w = r.row("root/a", "workload", "api").await;
    let rd = r.reader().await;
    let c = Catalog::open(&rd).expect("the catalog");
    let (_, def) = c.kind_of(&w).expect("its kind");
    let memory = Catalog::values(&def, &w).into_iter().find(|(_, name, _)| name == "memory").expect("the memory").2;
    assert_eq!((memory, w.rev), (ng_kinds::Value::Int(64 * MIB), 1), "a default the release changed is the object's still");
    drop(rd);
    open(&r, &seed_file()).await.expect("a second start");
    assert_eq!(r.reader().await.point().change, now.change, "a second start wrote something");
}

/// A release that asks for one thing the store cannot take brings nothing at all, and says each
/// reason with its code: the store's digest and its index are as they were.
#[tokio::test(flavor = "multi_thread")]
async fn a_refused_finalize_writes_nothing() {
    let refuse = async |r: &Rig<MemStore>, seed: &Json, want: &str| {
        let was = (r.digest().await, r.reader().await.point());
        let judged = Admission::judge(&r.reader().await, &seed_of(seed)).expect_err(want);
        let opened = open(r, seed).await.err().expect(want);
        assert!(judged.contains(want) && opened.contains(want), "{want}: {judged} / {opened}");
        assert_eq!((r.digest().await, r.reader().await.point()), was, "{want}: a refused start wrote something");
    };
    // A field of another type, beside everything the release could have brought.
    let mut other = seed_before();
    let env = named(&mut named(&mut other["kinds"], "node_session")["fields"], "agent");
    env["type"] = json!({"base": "int"});
    refuse(&before("type", other).await, &seed_file(), "P0508").await;
    // A kind the release brings, whose name a tenant took.
    let r = before("taken", seed_before()).await;
    let badge = json!({"class": "declared", "fields": [{"id": 1, "name": "x", "type": {"base": "int"}}]});
    r.apply("root/a", json!([put("kind", "badge", badge.clone())])).await;
    let mut more = seed_file();
    let mut kind = badge;
    kind["name"] = json!("badge");
    more["kinds"].as_array_mut().expect("kinds").push(kind);
    refuse(&r, &more, "P0515").await;
    // A controller that no longer writes a kind it has rows of.
    let mut wrote = seed_before();
    named(&mut wrote["controllers"], "retirement")["writes"] = json!(["outcome"]);
    let r = before("rows", wrote).await;
    let w = r.row("root/a", "workload", "api").await;
    let given = fields(json!({"changeset": "c", "target": ng_authz::id_text(w.id), "target_rev": "1", "state": "converged"}));
    let row = DecisionRow::Insert { id: id(1), kind: "outcome".into(), name: "api".into(), fields: given };
    r.admission.decide(&about(&r, "retirement", &w, vec![row]).await).await.expect("a row of its own");
    refuse(&r, &seed_file(), "P0522").await;
    // Another build of the same release, a later release's store, and one two releases behind.
    let r = new("versions", seed_file()).await;
    let mut j = seed_file();
    named(&mut j["controllers"], "instances")["budget"] = json!(21);
    refuse(&r, &j, "P0507").await;
    j["cluster_version"] = json!(0);
    refuse(&r, &j, "P0506").await;
    j["cluster_version"] = json!(3);
    refuse(&r, &j, "P0527").await;
}

/// What one changeset may ask of the turn everyone waits for: so many changes, so many
/// references, and objects of so many bytes, of which a default brings most here.
#[tokio::test(flavor = "multi_thread")]
async fn a_changeset_has_limits() {
    let r = new("limits", seed_file()).await;
    let list = json!({"base": "list", "elem": {"base": "ref", "ref": "k"}});
    let more = json!({"class": "declared", "fields": [
        {"name": "text", "type": {"base": "string"}, "default": "x".repeat(16 << 10)}, {"name": "to", "type": list}]});
    r.apply("root", json!([put("tenant", "a", json!({})), put("tenant", "b", json!({}))])).await;
    r.apply("root/a", json!([put("kind", "k", more)])).await;
    let many = |n: usize| Json::Array((0..n).map(|i| put("tenant", &format!("t{i}"), json!({}))).collect());
    assert_eq!(r.refused(&r.token, "root/b", many(1001)).await.0, ["P0602"]);
    r.apply("root/b", many(1000)).await;
    // 511 defaults of 16 KiB and their length come to less than 8 MiB, 512 to more.
    let given = |n: usize| Json::Array((0..n).map(|i| put("k", &format!("o{i}"), json!({}))).collect());
    assert_eq!(r.refused(&r.token, "root/a", given(512)).await.0, ["P0603"]);
    r.apply("root/a", given(500)).await;
    let refs = |n: usize| json!([put("k", "o0", json!({"to": vec!["o1"; n]}))]);
    assert_eq!(r.refused(&r.token, "root/a", refs(10_001)).await.0, ["P0602"]);
    r.apply("root/a", refs(10_000)).await;
}

/// A store holds 20,000 live tenants, the root among them. Who may not read the root is not told
/// how many there are.
#[tokio::test(flavor = "multi_thread")]
async fn a_store_holds_so_many_tenants() {
    let r = new("tenants", seed_file()).await;
    r.apply("root", json!([put("tenant", "a", json!({}))])).await;
    let bob = ng_authz::add_token(&r.tokens, "bob", "admin", "root/a", "never", None).expect("a token");
    r.admission.enrol().await.expect("bob enrolled");
    let some = |from: usize, to: usize| Json::Array((from..to).map(|i| put("tenant", &format!("t{i}"), json!({}))).collect());
    for i in 0..19 {
        r.apply("root/a", some(i * 1000, (i + 1) * 1000)).await;
    }
    let (codes, said) = r.refused(&r.token, "root/a", some(19_000, 19_999)).await;
    assert_eq!(codes, ["P0604"]);
    assert!(said.contains("holds 19002 of a budget of 20000"), "{said}");
    r.apply("root/a", some(19_000, 19_998)).await;
    let one = json!([put("tenant", "one-more", json!({}))]);
    let (codes, said) = r.refused(&bob, "root/a", one.clone()).await;
    assert_eq!(codes, ["P0604"]);
    assert!(!said.contains("20000"), "{said}");
    r.apply("root/a", json!([{"op": "delete", "kind": "tenant", "name": "t0"}])).await;
    r.apply("root/a", one).await;
}

/// The seed and the applier are one release.
#[test]
fn the_seed_is_the_release() {
    assert_eq!(seed_file()["cluster_version"], json!(ng_sqlstate::RELEASE));
}
