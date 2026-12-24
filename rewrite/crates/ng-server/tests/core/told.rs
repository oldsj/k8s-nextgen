//! What a tenant is told of a problem that leads to a workload it may not read. A call stays in its
//! tenant today, so no request brings one about, and views.py cannot: the diagnosis is written here
//! as its controller would write it.

use crate::rig::{Rig, folder, put, rig, seed_file, seed_of};
use crate::{about, fields, id};
use ng_admission::DecisionRow;
use ng_authz::{Answer, Read};
use ng_control::{Clocks, Control, Watched};
use ng_memstore::MemStore;
use ng_model::{Id, Row};
use ng_view::Views;
use serde_json::{Value as Json, json};
use std::collections::HashMap;
use std::sync::Arc;

async fn new(name: &str) -> Rig<MemStore> {
    rig(Arc::new(MemStore::new()), &folder(name), seed_of(&seed_file())).await
}

async fn workload(r: &Rig<MemStore>, tenant: &str, name: &str) -> Row {
    r.apply(tenant, json!([put("workload", name, json!({"image": "docker.io/library/busybox:1.37"}))])).await;
    r.row(tenant, "workload", name).await
}

fn text(id: Id) -> String {
    ng_authz::id_text(id)
}

async fn views(r: &Rig<MemStore>) -> Views {
    Views::new(Control::new(Arc::new(Watched::new(Arc::clone(&r.store))), r.admission.clone(), Vec::new(), Vec::new(), Clocks::default()).await.expect("the runtime"))
}

/// What is wrong in `root/amber`, as this token's person is told.
async fn problems(r: &Rig<MemStore>, views: &Views, token: &str) -> Vec<Json> {
    let q = HashMap::from([("tenant".to_owned(), "root/amber".to_owned())]);
    let (status, answer) = views.problems(&r.admission.reads(), token, &q).await;
    assert_eq!(status, 200, "{answer}");
    answer["problems"].as_array().expect("problems").clone()
}

#[tokio::test(flavor = "multi_thread")]
async fn a_callee_of_another_tenant_is_told_as_that_and_no_more() {
    let r = new("told-callee").await;
    for tenant in ["amber", "birch"] {
        r.apply("root", json!([put("tenant", tenant, json!({"memory": "1Gi"}))])).await;
    }
    let onyx = workload(&r, "root/birch", "onyx").await;
    let near = workload(&r, "root/amber", "near").await;
    let far = workload(&r, "root/amber", "far").await;
    // `far` waits for `near`, and that for the other tenant's.
    for (n, of, callee, code) in [(1, &near, &onyx, "R0102"), (2, &far, &near, "R0107")] {
        let given = fields(json!({"target": text(of.id), "target_rev": ng_authz::rev_text(of.rev), "code": "R0107", "state": "open",
            "facts": {"workload": of.name, "ran": "5000", "callee": callee.name, "callee_id": text(callee.id), "callee_code": code}}));
        let row = DecisionRow::Insert { id: id(n), kind: "diagnosis".into(), name: format!("{}/r0107", of.name), about: None, fields: given };
        r.admission.decide(&about(&r, "diagnoses", of, vec![row]).await).await.expect("the diagnosis");
    }
    let ann = r.token.clone();
    let bob = ng_authz::add_token(&r.tokens, "bob", "reader", "root/amber", "never", None).expect("a token");
    r.admission.enrol().await.expect("bob enrolled");
    let (views, reads) = (views(&r).await, r.admission.reads());
    let whole = problems(&r, &views, &ann).await;
    assert_eq!((&whole[1]["name"], &whole[1]["facts"]["callee"], &whole[1]["cause"]["is"]), (&json!("near"), &json!("onyx"), &json!("not_known")));
    let told = problems(&r, &views, &bob).await;
    let (far, near) = (&told[0], &told[1]);
    assert_eq!(near["facts"].as_object().expect("facts").keys().collect::<Vec<_>>(), ["ran", "workload"]);
    assert!(near["words"].as_str().expect("words").contains("a workload of another tenant"), "{near}");
    assert_eq!((&near["cause"]["is"], &near["cause"]["steps"]), (&json!("other_tenant"), &json!(0)));
    // The way there is their own as far as `near`.
    assert_eq!(far["facts"]["callee"], "near");
    assert_eq!((&far["cause"]["is"], &far["cause"]["through"]), (&json!("other_tenant"), &json!(["near"])));
    let q = HashMap::from([("tenant", "root/amber"), ("kind", "workload"), ("name", "near")].map(|(k, v)| (k.to_owned(), v.to_owned())));
    let explained = views.explain(&reads, &bob, &q).await.1;
    assert_eq!(&explained["problems"][0], near);
    for answer in [Json::from(told), explained] {
        let answer = answer.to_string();
        assert!(!answer.contains("onyx") && !answer.contains(&text(onyx.id)) && !answer.contains("R0102"), "{answer}");
    }
}

/// Which node serves a gateway, and what that is called, is the root's to know.
#[tokio::test(flavor = "multi_thread")]
async fn a_route_that_is_not_served_names_the_node_to_the_root_alone() {
    let r = new("told-route").await;
    let web = put("workload", "web", json!({"image": "docker.io/library/busybox:1.37", "ports": [{"port": 80}]}));
    r.apply("root", json!([
        put("domain", "home", json!({"domain": "home.internal", "certificates": "cluster"})),
        put("gateway", "front", json!({"node": "attic", "address": "192.0.2.10", "sign_in_host": "login.home.internal"})),
        put("tenant", "amber", json!({"memory": "1Gi", "gateway": "front"})),
    ])).await;
    r.apply("root/amber", json!([web, put("route", "page", json!({"host": "page.home.internal", "to": "web", "port": 80, "certificate": "cluster"}))])).await;
    let page = r.row("root/amber", "route", "page").await;
    let given = fields(json!({"target": text(page.id), "target_rev": ng_authz::rev_text(page.rev), "code": "R0212", "state": "open",
        "facts": {"route": "page", "node": "attic", "gateway": "front"}}));
    let row = DecisionRow::Insert { id: id(1), kind: "diagnosis".into(), name: "page/r0212".into(), about: None, fields: given };
    r.admission.decide(&about(&r, "sign-in", &page, vec![row]).await).await.expect("the diagnosis");
    // An outcome has a copy of the facts.
    let given = fields(json!({"changeset": text(id(9)), "target": text(page.id), "target_rev": ng_authz::rev_text(page.rev), "state": "failed", "reason": "diagnosed",
        "evidence": {"code": "R0212", "facts": "{\"route\":\"page\",\"node\":\"attic\",\"gateway\":\"front\"}"}}));
    let row = DecisionRow::Insert { id: id(2), kind: "outcome".into(), name: "page/outcome".into(), about: None, fields: given };
    r.admission.decide(&about(&r, "outcomes", &page, vec![row]).await).await.expect("the outcome");
    let bob = ng_authz::add_token(&r.tokens, "bob", "reader", "root/amber", "never", None).expect("a token");
    r.admission.enrol().await.expect("bob enrolled");
    let views = views(&r).await;
    let whole = &problems(&r, &views, &r.token).await[0];
    assert_eq!(whole["facts"], json!({"route": "page", "node": "attic", "gateway": "front"}));
    assert!(whole["words"].as_str().expect("words").contains("attic"), "{whole}");
    let told = &problems(&r, &views, &bob).await[0];
    assert_eq!(told["facts"], json!({"route": "page"}));
    // The rows as they are stored say no more to bob, and that something is kept from him.
    let of = |more: &[(&str, &str)]| -> HashMap<String, String> { [("tenant", "root/amber")].iter().chain(more).map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect() };
    let one = of(&[("kind", "diagnosis"), ("name", "page/r0212")]);
    for (read, q) in [(Read::Object, one.clone()), (Read::Objects, of(&[("kind", "diagnosis")])), (Read::History, one), (Read::Objects, of(&[("kind", "outcome")])), (Read::Diff, of(&[("from", "1")]))] {
        let raw = async |token: &str| {
            let Ok(Answer::Whole(answer)) = r.admission.reads().read(read, token, &q).await else { panic!("{read:?} is not answered, or in pieces") };
            String::from_utf8(answer).expect("text")
        };
        let (ann, bob) = (raw(&r.token).await, raw(&bob).await);
        assert!(ann.contains("attic") && ann.contains("front") && !ann.contains("withheld"), "{read:?}: {ann}");
        assert!(!bob.contains("attic") && !bob.contains("front") && bob.contains("withheld"), "{read:?}: {bob}");
    }
    let told = told.to_string();
    assert!(!told.contains("attic") && !told.contains("front") && !told.contains('?'), "{told}");
}

/// Who has a role on a tenant is told to who may read that tenant, and the others are counted.
#[tokio::test(flavor = "multi_thread")]
async fn a_route_for_members_names_those_that_the_asker_may_read() {
    let r = new("told-members").await;
    let web = put("workload", "web", json!({"image": "docker.io/library/busybox:1.37", "ports": [{"port": 80}]}));
    r.apply("root", json!([
        put("domain", "home", json!({"domain": "home.internal", "certificates": "cluster"})),
        put("gateway", "front", json!({"node": "attic", "address": "192.0.2.10", "sign_in_host": "login.home.internal"})),
        put("tenant", "amber", json!({"memory": "1Gi", "gateway": "front"})),
    ])).await;
    r.apply("root/amber", json!([web, put("route", "page", json!({"host": "page.home.internal", "to": "web", "port": 80, "who": "members", "certificate": "cluster"}))])).await;
    let bob = ng_authz::add_token(&r.tokens, "bob", "reader", "root/amber", "never", None).expect("a token");
    r.admission.enrol().await.expect("bob enrolled");
    let (views, reads) = (views(&r).await, r.admission.reads());
    let q = HashMap::from([("tenant", "root/amber"), ("kind", "route"), ("name", "page")].map(|(k, v)| (k.to_owned(), v.to_owned())));
    let whole = views.explain(&reads, &r.token, &q).await.1;
    assert_eq!((&whole["lets_in"]["members"], &whole["lets_in"]["more"]), (&json!(["ann", "bob"]), &Json::Null), "{whole}");
    let told = views.explain(&reads, &bob, &q).await.1;
    assert_eq!((&told["lets_in"]["members"], &told["lets_in"]["more"]), (&json!(["bob"]), &json!(1)), "{told}");
    assert!(!told["lets_in"].to_string().contains("ann"), "{told}");
}

/// A registry with no login lists one that asks for none. Half a login is a mistake.
#[tokio::test(flavor = "multi_thread")]
async fn a_registry_has_a_user_and_a_password_or_neither() {
    let r = new("told-registry").await;
    r.apply("root", json!([put("registry", "nas", json!({"address": "nas.example:5000"}))])).await;
    let half = r.refused(&r.token, "root", json!([put("registry", "half", json!({"address": "nas.example", "user": "ann"}))])).await;
    assert_eq!(half.0, ["P0108"], "{}", half.1);
}
