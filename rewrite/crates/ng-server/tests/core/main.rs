//! The core's rules that no request reaches, by admission's own functions on the memory store: a
//! controller's decision, and what a release brings to an older store. `golden` tests the second
//! on disk, with `ngd`. They are here because `ng-admission` may name no store, its tests included
//! (checks/deps.sh).
//!
//! A4's one break: with the read set ignored in admission's `decide.rs`, the race test fails.
#![forbid(unsafe_code)]

mod golden;
mod names;
mod people;
mod restores;
mod rig;
mod room;
mod sealed;
mod told;

use ng_admission::{Admission, Decision, DecisionRow, Refused};
use ng_authz::Catalog;
use ng_memstore::MemStore;
use ng_model::{Id, Index, Page, Read, Row, State};
use ng_storeapi::{Reader, Store};
use rig::{Rig, SEED, folder, named, put, rig, seed_before, seed_file, seed_of};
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

/// A decision of a controller about an object, that names it as read, and each node there is.
async fn about<S: Store>(r: &Rig<S>, controller: &str, target: &Row, rows: Vec<DecisionRow>) -> Decision {
    let nodes = {
        let rd = r.reader().await;
        let c = Catalog::open(&rd).expect("the catalog");
        let kind = c.kind_row(c.root, "node").expect("a read").expect("the kind").id;
        rd.list(c.root, kind, Page { after: None, limit: 100 }).expect("a list").items
    };
    Decision {
        controller: controller.into(),
        declared: r.row("root", "controller", controller).await.rev,
        tenant: target.tenant,
        target: Some(target.id),
        reason: "a test".into(),
        read_at: r.reader().await.point().index,
        reads: [target].into_iter().chain(nodes.iter().filter(|n| n.id != target.id)).map(read).collect(),
        rows,
        own: Vec::new(),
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
    let given = fields(json!({"node": node.name, "arch": "arm64", "kernel": "k", "bundle": 0, "runtime": "r", "runtime_id": "r", "cpus": 4,
        "memory": {"offered": offered, "kept": kept}, "disk": {"used": 0, "free": 1}}));
    let row = DecisionRow::Insert { id: id(n), kind: "node_facts".into(), name: node.name.clone(), about: None, fields: given };
    let d = about(r, "sessions", node, vec![row]).await;
    r.admission.decide(&d).await.expect("the node's facts");
}

/// A placement of a workload that declares this much, given 64 MiB beside it and charged 8 more.
fn placement(n: u8, workload: &Row, node: &str, mib: i64) -> DecisionRow {
    sized(n, workload, node, json!({"limit": (mib + 64) * MIB, "charge": (mib + 72) * MIB}))
}

fn sized(n: u8, workload: &Row, node: &str, sizes: Json) -> DecisionRow {
    let mut given = fields(json!({"instance": "0", "node": node, "generation": 1, "reason": "first", "workload": workload.name}));
    given.extend(fields(sizes));
    DecisionRow::Insert { id: id(n), kind: "placement".into(), name: format!("{}/0.{n}", workload.name), about: None, fields: given }
}

async fn workload(r: &Rig<MemStore>, name: &str, memory: &str) -> Row {
    r.apply("root", json!([put("workload", name, json!({"image": "docker.io/library/busybox:1.37", "memory": memory}))])).await;
    r.row("root", "workload", name).await
}

/// The race of D0101: a workload changes between a controller's read and its decision. The decision
/// names it as read, so it is refused and nothing is written; decided again from the new state it
/// is written. With the read set ignored the first one lands.
#[tokio::test(flavor = "multi_thread")]
async fn a_decision_from_an_object_that_changed_is_refused() {
    let r = new("race", seed_file()).await;
    let n = node(&r, "n1", json!({})).await;
    facts(&r, 1, &n, 4096 * MIB, 512 * MIB).await;
    let w = workload(&r, "api", "64Mi").await;
    let mut d = about(&r, "instances", &w, vec![placement(10, &w, "n1", 64)]).await;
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

/// A node is deleted until it has joined, and removed from then on. Nothing of it passes to the next
/// node of its name: not its session or its facts, not what it is charged, and not a decision that was
/// made from it.
#[tokio::test(flavor = "multi_thread")]
async fn what_a_removed_node_had_is_not_the_next_ones() {
    let r = new("joined", seed_file()).await;
    let delete = || json!([{"op": "delete", "kind": "node", "name": "n1"}]);
    let first = node(&r, "n1", json!({})).await;
    r.apply("root", delete()).await;
    let n = node(&r, "n1", json!({})).await;
    assert_ne!(n.id, first.id);
    let given = fields(json!({"node": "n1", "incarnation": "00000000-0000-7000-8000-000000000002", "key": "k"}));
    let row = DecisionRow::Insert { id: id(1), kind: "node_session".into(), name: "n1/1".into(), about: None, fields: given };
    r.admission.decide(&about(&r, "sessions", &n, vec![row]).await).await.expect("its session");
    facts(&r, 2, &n, 1024 * MIB, 512 * MIB).await;
    let (a, b) = (workload(&r, "a", "512Mi").await, workload(&r, "b", "512Mi").await);
    r.admission.decide(&about(&r, "instances", &a, vec![placement(10, &a, "n1", 512)]).await).await.expect("a placement");
    r.apply("root", json!([put("gateway", "edge", json!({"node": "n1", "address": "192.0.2.10"}))])).await;

    // Whoever may not, or not yet, changes nothing; nor does a plan.
    let before = r.digest().await;
    assert_eq!(r.refused(&r.token, "root", delete()).await.0, ["P0528"]);
    let remove = async |token: &str, request: u8, plan| r.admission.remove_node(token, "n1", format!("00000000-0000-7000-8000-0000000000{request:02x}"), plan).await;
    let has = |answer: &Json, code: &str| answer["error"].as_str().is_some_and(|e| e.contains(code));
    let (status, answer) = remove(&r.token, 1, false).await;
    assert!(status == 409 && has(&answer, "A0105"), "{answer}");
    assert_eq!(r.digest().await, before);
    r.apply("root", json!([{"op": "delete", "kind": "gateway", "name": "edge"}, put("tenant", "t", json!({}))])).await;
    let bob = ng_authz::add_token(&r.tokens, "bob", "admin", "root/t", "never", None).expect("a token");
    r.admission.enrol().await.expect("bob enrolled");
    let before = r.digest().await;
    let (status, answer) = remove(&bob, 2, false).await;
    assert!(status == 403 && has(&answer, "A0101"), "{answer}");
    let (status, plan) = remove(&r.token, 3, true).await;
    assert_eq!((status, &plan["stops"][0]["name"], r.digest().await), (200, &json!("a"), before), "{plan}");

    let late = about(&r, "instances", &b, vec![placement(11, &b, "n1", 512)]).await;
    let (status, removed) = remove(&r.token, 4, false).await;
    assert_eq!((status, &removed["stops"]), (200, &plan["stops"]), "{removed}");
    let again = remove(&r.token, 4, false).await.1;
    assert_eq!((&again["index"], &again["replayed"]), (&removed["index"], &json!(true)), "the same request again is the same removal");
    {
        let rd = r.reader().await;
        let row = |n| rd.get(id(n)).expect("a read").expect("a row");
        let c = Catalog::open(&rd).expect("the catalog");
        let (_, def) = c.kind_of(&row(1)).expect("its kind");
        let of = |name: &str| Catalog::values(&def, &row(1)).into_iter().find(|(_, field, _)| field == name).expect("a field").2;
        assert_eq!((row(1).state, of("state"), of("key")), (State::Live, ng_kinds::Value::Str("removed".into()), ng_kinds::Value::Str("k".into())));
        assert_eq!(row(2).state, State::Retired, "its facts");
    }
    assert_eq!(code(r.admission.decide(&late).await), "D0101", "a decision made before the removal was written");
    let second = node(&r, "n1", json!({})).await;
    facts(&r, 3, &second, 1024 * MIB, 512 * MIB).await;
    assert_eq!(code(r.admission.decide(&late).await), "D0101", "a decision made for the first was written for the second");
    let unread = Decision { reads: vec![read(&b)], ..about(&r, "instances", &b, vec![placement(11, &b, "n1", 512)]).await };
    assert_eq!(code(r.admission.decide(&unread).await), "D0101", "a decision that did not read its node was written");
    let b = about(&r, "instances", &b, vec![placement(11, &b, "n1", 512)]).await;
    r.admission.decide(&b).await.expect("the second has all of its room");
}

/// Two placements decided from one state both ask for a node's last room: one is written. A node
/// holds no more than it says it offers, never more than its memory less 512 MiB, unless its object
/// allows more, and one that has said nothing is given nothing.
#[tokio::test(flavor = "multi_thread")]
async fn a_node_is_never_given_more_memory_than_it_has() {
    let r = new("room", seed_file()).await;
    let n = node(&r, "n1", json!({})).await;
    let (a, b) = (workload(&r, "a", "256Mi").await, workload(&r, "b", "256Mi").await);
    let place = async |w: &Row, n: u8, mib: i64| {
        let mut d = about(&r, "instances", w, vec![placement(n, w, "n1", mib)]).await;
        d.reads.push(read(&r.row("root", "node", "n1").await));
        d
    };
    assert_eq!(code(r.admission.decide(&place(&a, 10, 256).await).await), "D0101", "a node that has reported nothing");

    // 1168 MiB in all, so 656 MiB to give though it offers more: two of 256 and 72 MiB fit exactly.
    facts(&r, 1, &n, 1024 * MIB, 144 * MIB).await;
    let c = workload(&r, "c", "32Mi").await;
    let (first, second, third) = (place(&a, 10, 256).await, place(&b, 11, 256).await, place(&c, 12, 32).await);
    r.admission.decide(&first).await.expect("the first");
    r.admission.decide(&second).await.expect("the second, which fits to the byte");
    let before = r.digest().await;
    assert_eq!(code(r.admission.decide(&third).await), "D0101", "a placement past the node's memory was written");
    assert_eq!(r.digest().await, before);

    // The same instance placed again takes no more, when its placement ends in the same decision.
    let old = r.row("root", "placement", "a/0.10").await;
    let again = about(&r, "instances", &a, vec![DecisionRow::End { id: old.id, prev: old.rev }, placement(13, &a, "n1", 256)]).await;
    r.admission.decide(&again).await.expect("a replacement on a full node");

    node(&r, "n1", json!({"memory_overcommit": "1.2"})).await;
    r.admission.decide(&place(&c, 12, 32).await).await.expect("a node a person overcommits");
}

/// A placement says what its instance may take and what its node is charged, and neither is below
/// what it is made of: a charge that is too small would let a node be given more than it has.
#[tokio::test(flavor = "multi_thread")]
async fn a_placement_is_charged_what_its_instance_may_take() {
    let r = new("sizes", seed_file()).await;
    let n = node(&r, "n1", json!({})).await;
    facts(&r, 1, &n, 4096 * MIB, 512 * MIB).await;
    let w = workload(&r, "api", "256Mi").await;
    let before = r.digest().await;
    for wrong in [json!({"limit": 320 * MIB, "charge": 319 * MIB}), json!({"limit": 255 * MIB, "charge": 328 * MIB}), json!({"limit": 320 * MIB}), json!({"charge": 328 * MIB})] {
        let d = about(&r, "instances", &w, vec![sized(10, &w, "n1", wrong.clone())]).await;
        assert_eq!(code(r.admission.decide(&d).await), "P0203", "{wrong} was written");
    }
    assert_eq!(r.digest().await, before);
    let d = about(&r, "instances", &w, vec![placement(10, &w, "n1", 256)]).await;
    r.admission.decide(&d).await.expect("the sizes in their order");
}

/// A controller writes the kinds it declares, under the declaration that is current, and no row of
/// another's.
#[tokio::test(flavor = "multi_thread")]
async fn a_controller_writes_what_it_declares() {
    let r = new("declared", seed_file()).await;
    let w = workload(&r, "api", "64Mi").await;
    let seen = |code: &str| fields(json!({"changeset": "c", "target": ng_authz::id_text(w.id), "target_rev": "1", "state": code}));
    let row = DecisionRow::Insert { id: id(1), kind: "outcome".into(), name: "api".into(), about: None, fields: seen("progressing") };
    assert_eq!(code(r.admission.decide(&about(&r, "instances", &w, vec![row.clone()]).await).await), "D0108");
    let mut d = about(&r, "outcomes", &w, vec![row]).await;
    d.declared += 1;
    assert_eq!(code(r.admission.decide(&d).await), "D0109");
    d.declared -= 1;
    r.admission.decide(&d).await.expect("the outcome");

    // Two controllers declare that they write diagnoses, and neither may touch the other's row.
    let full = fields(json!({"target": ng_authz::id_text(w.id), "target_rev": "1", "code": "R0101", "state": "open"}));
    let open = DecisionRow::Insert { id: id(2), kind: "diagnosis".into(), name: "api/r0101".into(), about: None, fields: full };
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
    named(&mut wrote["controllers"], "secrets")["writes"] = json!(["diagnosis", "outcome"]);
    let r = before("rows", wrote).await;
    let w = r.row("root/a", "workload", "api").await;
    let given = fields(json!({"changeset": "c", "target": ng_authz::id_text(w.id), "target_rev": "1", "state": "converged"}));
    let row = DecisionRow::Insert { id: id(1), kind: "outcome".into(), name: "api".into(), about: None, fields: given };
    r.admission.decide(&about(&r, "secrets", &w, vec![row]).await).await.expect("a row of its own");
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

/// A person may take a field that nothing enforces for a guard. So one that would guard something is
/// refused by its name, and one that guards nothing is taken and said, when it is written and at no
/// other put.
#[tokio::test(flavor = "multi_thread")]
async fn what_this_release_does_not_do_is_refused_or_said() {
    let r = new("not-built", seed_file()).await;
    let image = "docker.io/library/busybox:1.37";
    r.apply("root", json!([put("workload", "web", json!({"image": image, "ports": [{"port": 80}]}))])).await;
    let plan = async |list: &str, one: Json| -> Vec<(String, String)> {
        let body = json!({"tenant": "root", "changeset": {"changes": [one]}}).to_string();
        let (status, answer) = r.admission.plan(&r.token, body.as_bytes()).await;
        assert_eq!(status, 200, "{answer}");
        let text = |j: &Json| j.as_str().unwrap_or_default().to_owned();
        answer[list].as_array().into_iter().flatten().map(|x| (text(&x["code"]), text(&x["field"]))).collect()
    };
    let one = |code: &str, field: &str| vec![(code.to_owned(), field.to_owned())];
    let with = |mut base: Json, more: Json| {
        base.as_object_mut().expect("an object").extend(fields(more));
        base
    };

    r.apply("root", json!([
        put("domain", "own", json!({"domain": "example.test", "dns": "cloudflare", "credential": "zone"})),
        put("domain", "home", json!({"domain": "home.internal", "certificates": "cluster"})),
        put("gateway", "edge", json!({"node": "n1", "address": "192.0.2.10", "sign_in_host": "sign-in.home.internal"})),
    ])).await;
    let route = |more: Json| put("route", "web", with(json!({"host": "web.example.test", "to": "web", "port": 80, "gateway": "edge"}), more));
    let tenant = |more: Json| put("tenant", "home", more);
    for (field, asks) in [
        ("hostnames", tenant(json!({"hostnames": ["home.example.test"]}))),
        ("where", route(json!({"where": "internet"}))),
        ("certificate", route(json!({"certificate": "own"}))),
        ("certificate", route(json!({"certificate": "supplied"}))),
    ] {
        assert_eq!(plan("rejections", asks.clone()).await, one("P0525", field), "{asks}");
        assert_eq!(r.refused(&r.token, "root", json!([asks])).await.0, ["P0525"]);
    }
    let both = plan("rejections", route(json!({"where": "internet", "certificate": "own"}))).await;
    assert_eq!(both, [one("P0525", "where"), one("P0525", "certificate")].concat());
    for asks in [
        tenant(json!({})),
        tenant(json!({"hostnames": []})),
        route(json!({})),
        route(json!({"groups": [], "where": "private", "certificate": "shared"})),
        route(json!({"host": "web.home.internal", "certificate": "cluster"})),
    ] {
        assert_eq!(plan("rejections", asks.clone()).await, [], "{asks}");
        r.apply("root", json!([asks])).await;
    }

    let volume = |more: Json| put("volume", "data", with(json!({"class": "pinned", "size": "1Gi"}), more));
    let web = |more: Json| put("workload", "web", with(json!({"image": image, "ports": [{"port": 80}]}), more));
    let not_backed_up = || one("W0305", "backup");
    let not_replaced = || one("W0525", "cut_off");
    for (asks, says) in [
        (volume(json!({"backup": "off"})), vec![]),
        (volume(json!({"backup": "on"})), not_backed_up()),
        (volume(json!({"backup_every": "2h"})), vec![]),
        (volume(json!({"backup": "off"})), vec![]),
        (put("volume", "more", json!({"class": "pinned", "size": "1Gi"})), not_backed_up()),
        (web(json!({"cut_off": "replace-now"})), not_replaced()),
        (web(json!({"cut_off": "replace-now", "env": {"A": "1"}})), vec![]),
        (web(json!({})), vec![]),
    ] {
        assert_eq!(plan("warnings", asks.clone()).await, says, "{asks}");
        r.apply("root", json!([asks])).await;
    }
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

/// A tenant with a quota of tenants holds that many, and what it was given is there: the tenants
/// of others never use it up, and it never meets the store's own limit.
#[tokio::test(flavor = "multi_thread")]
async fn a_quota_of_tenants_is_kept_for_its_tenant() {
    let r = new("quota-of-tenants", seed_file()).await;
    let with = |name: &str, n: u32| put("tenant", name, json!({"tenants": n}));
    let some = |name: &str, n: usize| Json::Array((0..n).map(|i| put("tenant", &format!("{name}{i}"), json!({}))).collect());
    // The root, a and what it may hold, and b.
    r.apply("root", json!([with("a", 1_000), put("tenant", "b", json!({}))])).await;
    let bob = ng_authz::add_token(&r.tokens, "bob", "admin", "root/a", "never", None).expect("a token");
    r.admission.enrol().await.expect("bob enrolled");
    for i in 0..18 {
        r.apply("root/b", some(&format!("t{i}-"), 1_000)).await;
    }
    r.apply("root/b", some("last", 997)).await;
    let (codes, said) = r.refused(&r.token, "root/b", some("more", 1)).await;
    assert_eq!(codes, ["P0604"]);
    assert!(said.contains("holds 20000 of a budget of 20000"), "{said}");

    // A tenant below counts as itself and its quota, and is not deleted while it holds any.
    r.apply("root/a", json!([with("x", 500)])).await;
    r.apply("root/a/x", some("t", 500)).await;
    let (codes, said) = r.refused(&bob, "root/a/x", some("more", 1)).await;
    assert_eq!(codes, ["Q0204"]);
    assert!(said.contains("root/a/x has a quota of 500 tenants and holds 500"), "{said}");
    let (codes, said) = r.refused(&r.token, "root/a", json!([{"op": "delete", "kind": "tenant", "name": "x"}])).await;
    assert_eq!(codes, ["P0410"]);
    assert!(said.contains("holds at least 1 tenant (t0)"), "{said}");
    let (codes, said) = r.refused(&bob, "root/a", some("t", 500)).await;
    assert_eq!(codes, ["Q0204"]);
    assert!(said.contains("holds 501, and this changeset asks 500 more"), "{said}");
    r.apply("root/a", some("t", 499)).await;

    // A quota set on a tenant that has some, one below what it holds, and one taken away.
    let set = async |n: u32| r.refused(&r.token, "root", json!([with("b", n)])).await.0;
    assert_eq!(set(18_996).await, ["Q0204"]);
    assert_eq!(set(18_998).await, ["P0604"]);
    r.apply("root", json!([with("b", 18_997)])).await;
    assert_eq!(r.refused(&r.token, "root/b", some("more", 1)).await.0, ["Q0204"]);
    r.apply("root", json!([with("b", 0), with("a", 0)])).await;
    assert_eq!(r.refused(&bob, "root/a", some("more", 1)).await.0, ["P0604"]);
}

/// An agent writes where its own line and a line of its person both reach, wherever each holds,
/// and an agent ends with its person: one added again under the name is another person.
#[tokio::test(flavor = "multi_thread")]
async fn an_agent_holds_no_more_than_its_person() {
    let r = new("agents", seed_file()).await;
    r.apply("root", json!([put("tenant", "a", json!({})), put("tenant", "b", json!({}))])).await;
    r.apply("root/a", json!([put("tenant", "x", json!({})), put("tenant", "y", json!({}))])).await;
    let add = |person: &str, role: &str, tenant: &str, agent: Option<&str>| ng_authz::add_token(&r.tokens, person, role, tenant, "never", agent);
    let writes = async |token: &str, tenant: &str| {
        r.admission.enrol().await.expect("enrolled");
        let one = json!({"tenant": tenant, "changeset": {"changes": [put("workload", "w", json!({"image": "docker.io/library/busybox:1.37"}))]}});
        let (status, answer) = r.admission.plan(token, one.to_string().as_bytes()).await;
        assert!(status == 200 || answer["code"] == "A0101", "{answer}");
        status == 200
    };
    assert!(add("bob", "admin", "root", Some("bot")).is_err(), "an agent of a person with no line");
    let person = add("bob", "admin", "root/a/x", None).expect("a token");
    let wide = add("bob", "admin", "root", Some("wide")).expect("a token");
    let deep = add("bob", "admin", "root/a/y", Some("deep")).expect("a token");
    let mut seen = Vec::new();
    for t in ["root", "root/a", "root/a/x", "root/a/y", "root/b"] {
        seen.push((writes(&wide, t).await, writes(&deep, t).await));
    }
    assert_eq!(seen, [(false, false), (false, false), (true, false), (false, false), (false, false)]);
    let reader = add("bob", "reader", "root", None).expect("a token");
    assert!(!writes(&wide, "root/b").await && !writes(&deep, "root/a/y").await, "its person only reads there");
    let above = add("bob", "admin", "root/a", None).expect("a token");
    assert!(writes(&wide, "root/a").await && writes(&deep, "root/a/y").await && !writes(&deep, "root/a").await);

    for t in [&person, &reader, &above] {
        ng_authz::remove_token(&r.tokens, t).expect("removed");
    }
    assert!(!writes(&wide, "root/a/x").await, "its person has no line left");
    let again = add("bob", "admin", "root", None).expect("a token");
    assert!(writes(&again, "root/a/x").await && !writes(&wide, "root/a/x").await, "another person has the name");
    let new = add("bob", "admin", "root", Some("wide")).expect("a token");
    assert!(writes(&new, "root/a/x").await && !writes(&wide, "root/a/x").await);
}

/// A node takes a user by its number, up to a signed 32-bit reader's. One it cannot read would cost
/// it every workload it has.
#[tokio::test(flavor = "multi_thread")]
async fn a_user_is_a_number_a_node_takes() {
    let r = new("users", seed_file()).await;
    let with = |more: Json| {
        let mut f = json!({"image": "docker.io/library/busybox:1.37"});
        f.as_object_mut().expect("fields").extend(more.as_object().expect("fields").clone());
        json!([put("workload", "w", f)])
    };
    for bad in ["postgres", "1000:postgres", "1000:", ":1000", "+1", "-1", " 1", "1:2:3", "2147483648", "0x10"] {
        let (codes, said) = r.refused(&r.token, "root", with(json!({"user": bad}))).await;
        assert_eq!(codes, ["P0104"], "{bad}: {said}");
    }
    let secret = |user: i64| with(json!({"secrets": [{"secret": "s", "path": "/run/secrets/s", "user": user}]}));
    assert_eq!(r.refused(&r.token, "root", secret(2_147_483_648)).await.0, ["P0104"]);
    assert_eq!(r.refused(&r.token, "root", secret(2_147_483_647)).await.0, ["P0541"]);
    for good in ["0", "1000", "1000:0", "2147483647:2147483647", ""] {
        r.apply("root", with(json!({"user": good}))).await;
    }
}

/// One of the cluster's own figures.
async fn figure(r: &Rig<MemStore>, name: &str) -> u64 {
    let (status, all) = r.admission.reads().status(&r.token, &std::collections::HashMap::new()).await;
    assert_eq!(status, 200, "{all}");
    let one = all.as_array().expect("figures").iter().find(|f| f["name"] == name).expect("the figure");
    one["value"].as_str().expect("text").parse().expect("a number")
}

/// A controller waits beside the root's tenants, for two turns at most whatever one of them sends:
/// the one that is out and one of the tenant's.
#[tokio::test(flavor = "multi_thread")]
async fn a_controller_does_not_wait_behind_a_tenant() {
    let r = new("beside", seed_file()).await;
    r.apply("root", json!([put("tenant", "a", json!({}))])).await;
    let w = workload(&r, "api", "64Mi").await;
    let sends = (0..8).map(|n| ng_authz::add_token(&r.tokens, &format!("p{n}"), "admin", "root/a", "never", None).expect("a token"));
    let sends: Vec<String> = sends.collect();
    r.admission.enrol().await.expect("enrolled");
    let load: Vec<_> = (0..32)
        .map(|n| {
            let (admission, token) = (r.admission.clone(), sends[n % 8].clone());
            tokio::spawn(async move {
                for i in 0.. {
                    let some: Vec<Json> = (0..50).map(|k| put("tenant", &format!("t{n}-{k}"), json!({"description": i.to_string()}))).collect();
                    let body = json!({"tenant": "root/a", "changeset": {"changes": some}}).to_string();
                    let (status, answer) = admission.apply(&token, body.as_bytes()).await;
                    assert_eq!(status, 200, "{answer}");
                }
            })
        })
        .collect();
    while figure(&r, "writes_waiting").await < 16 {
        tokio::task::yield_now().await;
    }
    for i in 0..40 {
        let full = fields(json!({"target": ng_authz::id_text(w.id), "target_rev": "1", "code": "R0101", "state": "open"}));
        let open = DecisionRow::Insert { id: id(i + 1), kind: "diagnosis".into(), name: "api/r0101".into(), about: None, fields: full };
        for row in [open, DecisionRow::End { id: id(i + 1), prev: 1 }] {
            let d = about(&r, "diagnoses", &w, vec![row]).await;
            let sent = r.reader().await.point().index.0;
            let written = r.admission.decide(&d).await.expect("the decision").0;
            assert!(written - sent <= 3, "written {} entries after it was sent", written - sent);
        }
    }
    assert!(figure(&r, "writes_waiting").await >= 16, "the load went away");
    load.iter().for_each(tokio::task::JoinHandle::abort);
}

/// A token removed while its write waits for a turn writes nothing.
#[tokio::test(flavor = "multi_thread")]
async fn a_token_removed_while_it_waits_writes_nothing() {
    let r = new("removed", seed_file()).await;
    r.apply("root", json!([put("tenant", "a", json!({})), put("tenant", "b", json!({}))])).await;
    let bob = ng_authz::add_token(&r.tokens, "bob", "admin", "root/b", "never", None).expect("a token");
    r.admission.enrol().await.expect("enrolled");
    let send = |token: &str, tenant: &str, changes: Json| {
        let (admission, token, body) = (r.admission.clone(), token.to_owned(), json!({"tenant": tenant, "changeset": {"changes": changes}}).to_string());
        tokio::spawn(async move { admission.apply(&token, body.as_bytes()).await })
    };
    let turns = figure(&r, "write_turns").await;
    let long = send(&r.token, "root/a", (0..1000).map(|n| put("tenant", &format!("t{n}"), json!({}))).collect());
    while figure(&r, "write_turns").await == turns {}
    let waits = send(&bob, "root/b", json!([put("tenant", "late", json!({}))]));
    while figure(&r, "writes_waiting").await == 0 {}
    ng_authz::remove_token(&r.tokens, &bob).expect("removed");
    assert!(!long.is_finished(), "the long turn ended before the token was removed");
    assert_eq!(waits.await.expect("an answer").0, 401);
    assert_eq!(long.await.expect("an answer").0, 200);
}

/// The token file is its owner's alone after every change, whatever it was before.
/// The largest workload admission takes is an instance that one frame to its node holds, and one
/// more of anything counted is refused.
#[tokio::test(flavor = "multi_thread")]
async fn the_largest_instance_fits_a_frame() {
    const TEXT: usize = 256 << 10;
    let r = new("largest", seed_file()).await;
    // A quotation mark takes two bytes in JSON, and nothing a path may hold takes more.
    let path = |under: &str, n: usize| format!("{under}/{n:03}{}", "\"".repeat(251 - under.len()));
    let host = |n: usize| format!("{n:03}.{}", ["a".repeat(63), "b".repeat(63), "c".repeat(63), "d".repeat(57)].join("."));
    let (field, wide) = ("\"".repeat(63), u32::try_from(i32::MAX).expect("a user"));
    let some = |n: usize, one: &dyn Fn(usize) -> Json| (0..n).map(one).collect::<Vec<_>>();
    let env: Map<String, Json> = (0..4096).map(|n| (format!("V{n:04}"), json!(""))).collect();
    let command = "c".repeat(TEXT - json!(env).to_string().len() - 4);
    let image = "i".repeat(505);
    let asked = json!({
        "image": format!("{image}:latest"), "command": [command], "env": env, "user": format!("{wide}"),
        "ports": some(256, &|n| json!({"port": 65535 - n, "ipv4": true})),
        "memory": "64Gi", "root_size": "64Gi", "stop_grace": "300s",
        "scratch": some(8, &|n| json!(path("/s", n))),
        "mounts": some(64, &|n| json!({"volume": "v", "path": path("/m", n)})),
        "files": some(64, &|n| json!({"path": path("/f", n), "text": "", "user": wide})),
        "secrets": some(256, &|n| json!({"secret": "s", "field": field, "path": path("/run/secrets", n), "version": i64::MAX, "user": wide})),
        "outside": some(256, &|n| json!({"destination": host(n), "port": 65535})),
        "calls": some(256, &|n| json!(format!("w{n}"))),
    });
    let refused = async |fields: &Json| {
        let body = json!({"tenant": "root", "changeset": {"changes": [put("workload", "web", fields.clone())]}}).to_string();
        let (status, answer) = r.admission.plan(&r.token, body.as_bytes()).await;
        assert_eq!(status, 200, "{answer}");
        answer["rejections"].as_array().expect("rejections").iter().map(|x| format!("{} {}", x["code"], x["field"]).replace('"', "")).collect::<Vec<_>>()
    };
    // What it names is not there, which is all that is wrong with it.
    let mut why = refused(&asked).await;
    why.sort();
    why.dedup();
    assert_eq!(why, ["P0541 secrets", "P0547 mounts"]);
    for counted in ["ports", "calls", "outside", "secrets", "mounts", "scratch"] {
        let mut more = asked.clone();
        let list = more[counted].as_array_mut().expect("a list");
        list.push(list[0].clone());
        assert_eq!(refused(&more).await, [format!("P0104 {counted}")]);
    }
    let mut more = asked.clone();
    more["command"] = json!([]);
    more["env"]["ONE_MORE"] = json!("");
    assert_eq!(refused(&more).await, ["P0104 env"]);

    let id = "ab".repeat(16);
    let user = json!({"uid": wide, "gid": wide});
    let file = |under: &str, n| json!({"File": {"path": path(under, n), "mode": 0o444, "owner": wide}});
    let item = json!({"Instance": {
        "id": id, "tenant": id, "workload": id, "generation": u64::MAX, "image": {"Oci": {"repository": image, "at": {"Tag": "latest"}}}, "private": false,
        "login": {"user": "u".repeat(255), "secret": id, "version": i64::MAX, "field": "f".repeat(63)},
        "command": asked["command"], "env": some(4096, &|n| json!({"name": format!("V{n:04}"), "value": ""})), "user": user,
        "ports": asked["ports"], "memory": u64::MAX, "limit": u64::MAX, "root_bytes": u64::MAX, "scratch": asked["scratch"],
        "mounts": some(64, &|n| json!({"volume": id, "path": path("/m", n)})),
        "files": some(64, &|n| json!({"path": path("/f", n), "mode": 0o444, "owner": wide, "sha256": "ab".repeat(32), "bytes": 512 << 10})),
        "secrets": some(256, &|n| json!({"secret": id, "version": i64::MAX, "field": field, "to": file("/run/secrets", n)})),
        "outside": some(256, &|n| json!({"to": {"Name": host(n)}, "port": 65535})),
        "address": "fdaa:bbbb:cccc:dddd:aaaa:bbbb:cccc:dddd", "isolation": "Sandbox", "lifecycle": "Service", "stop_grace_ms": 300_000,
    }});
    let item: ng_nodeproto::v1::Item = serde_json::from_value(item).expect("an instance");
    let frame = ng_nodeproto::frame::encode(&ng_nodeproto::v1::ToNode::Put(item)).expect("it fits a frame");
    // Were most of the frame free, the limits would be tighter than they have to be.
    assert!(frame.len() > 600 << 10, "{} bytes", frame.len());
}

#[test]
fn the_token_file_is_never_wider() {
    use std::os::unix::fs::PermissionsExt;
    let dir = rig::folder("token-file");
    std::fs::create_dir_all(&dir).expect("a folder");
    let file = dir.join("tokens");
    let mode = || std::fs::metadata(&file).expect("the file").permissions().mode() & 0o777;
    let token = ng_authz::add_token(&file, "ann", "admin", "root", "never", None).expect("a token");
    let mut modes = vec![mode()];
    for before in [0o644, 0o400] {
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(before)).expect("a mode");
        let bob = ng_authz::add_token(&file, "bob", "reader", "root", "never", None).expect("a token");
        modes.push(mode());
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(before)).expect("a mode");
        ng_authz::remove_token(&file, &bob).expect("removed");
        modes.push(mode());
    }
    assert_eq!(modes, [0o600, 0o600, 0o600, 0o400, 0o400]);
    assert_eq!(std::fs::read_dir(&dir).expect("the folder").count(), 1, "nothing is left beside it");
    ng_authz::remove_token(&file, &token).expect("removed");
}

/// The seed and the applier are one release.
#[test]
fn the_seed_is_the_release() {
    assert_eq!(seed_file()["cluster_version"], json!(ng_sqlstate::RELEASE));
}

/// Two bundles of one release with two seeds would refuse each other's store. Whoever cuts a release
/// writes the pin; after that, another seed is another release.
#[test]
fn the_seed_of_a_release_that_was_cut_stays() {
    let pin = format!("{}/../../pins/seed-{}.txt", env!("CARGO_MANIFEST_DIR"), ng_sqlstate::RELEASE);
    let Ok(pin) = std::fs::read_to_string(pin) else { return };
    let sum: String = ng_crypto::sha256(SEED.as_bytes()).iter().map(|b| format!("{b:02x}")).collect();
    assert_eq!(pin, format!("{sum}  kinds.json\n"), "the seed is another than that of release {}", ng_sqlstate::RELEASE);
}
