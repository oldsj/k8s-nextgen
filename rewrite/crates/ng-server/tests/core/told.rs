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
    let facts = json!({"route": "page", "node": "attic", "gateway": "front"});
    a_routes_facts(("sign-in", "R0212"), facts, json!({"route": "page"}), &["attic", "front"]).await;
}

/// Whoever makes routes can ask for any name of a zone. What the zone holds there may be in no public
/// answer, and is the root's to know, but for its types.
#[tokio::test(flavor = "multi_thread")]
async fn a_name_that_somebody_else_holds_gives_no_address_to_a_tenant() {
    let facts = json!({"host": "page.home.internal", "holds": "A 198.51.100.7, AAAA 2001:db8::7, MX", "want": "A 192.0.2.10", "domain": "home"});
    let told = json!({"host": "page.home.internal", "holds": "A, AAAA, MX", "want": "A", "domain": "home"});
    a_routes_facts(("records", "R0213"), facts, told, &["198.51.100.7", "2001:db8::7", "192.0.2.10"]).await;
}

/// What a diagnosis of a route in a tenant says to a reader of the root, and to one of the tenant in
/// every way that it can be read: nothing of what is `kept`.
async fn a_routes_facts((controller, code): (&str, &str), facts: Json, to_tenant: Json, kept: &[&str]) {
    let r = new(&format!("told-{code}")).await;
    let web = put("workload", "web", json!({"image": "docker.io/library/busybox:1.37", "ports": [{"port": 80}]}));
    r.apply("root", json!([
        put("domain", "home", json!({"domain": "home.internal", "certificates": "cluster"})),
        put("gateway", "front", json!({"node": "attic", "address": "192.0.2.10", "sign_in_host": "login.home.internal"})),
        put("tenant", "amber", json!({"memory": "1Gi", "gateway": "front"})),
    ])).await;
    r.apply("root/amber", json!([web, put("route", "page", json!({"host": "page.home.internal", "to": "web", "port": 80, "certificate": "cluster"}))])).await;
    let page = r.row("root/amber", "route", "page").await;
    let name = format!("page/{}", code.to_lowercase());
    let given = fields(json!({"target": text(page.id), "target_rev": ng_authz::rev_text(page.rev), "code": code, "state": "open", "facts": facts}));
    let row = DecisionRow::Insert { id: id(1), kind: "diagnosis".into(), name: name.clone(), about: None, fields: given };
    r.admission.decide(&about(&r, controller, &page, vec![row]).await).await.expect("the diagnosis");
    // An outcome has a copy of the facts.
    let given = fields(json!({"changeset": text(id(9)), "target": text(page.id), "target_rev": ng_authz::rev_text(page.rev), "state": "failed", "reason": "diagnosed",
        "evidence": {"code": code, "facts": facts.to_string()}}));
    let row = DecisionRow::Insert { id: id(2), kind: "outcome".into(), name: "page/outcome".into(), about: None, fields: given };
    r.admission.decide(&about(&r, "outcomes", &page, vec![row]).await).await.expect("the outcome");
    let bob = ng_authz::add_token(&r.tokens, "bob", "reader", "root/amber", "never", None).expect("a token");
    r.admission.enrol().await.expect("bob enrolled");
    let views = views(&r).await;
    let whole = &problems(&r, &views, &r.token).await[0];
    assert_eq!(whole["facts"], facts);
    assert!(whole["words"].as_str().expect("words").contains(kept[0]), "{whole}");
    let told = &problems(&r, &views, &bob).await[0];
    assert_eq!(told["facts"], to_tenant);
    let none = |text: &str| kept.iter().all(|k| !text.contains(k));
    let q = HashMap::from([("tenant", "root/amber"), ("kind", "route"), ("name", "page")].map(|(k, v)| (k.to_owned(), v.to_owned())));
    let explained = async |token: &str| views.explain(&r.admission.reads(), token, &q).await.1;
    let (whole, own) = (explained(&r.token).await, explained(&bob).await);
    assert!(whole.to_string().contains(kept[0]), "{whole}");
    assert_eq!(&own["problems"][0], told);
    assert!(none(&own.to_string()), "{own}");
    // The rows as they are stored say no more to bob, and that something is kept from him.
    let of = |more: &[(&str, &str)]| -> HashMap<String, String> { [("tenant", "root/amber")].iter().chain(more).map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect() };
    let one = of(&[("kind", "diagnosis"), ("name", name.as_str())]);
    for (read, q) in [(Read::Object, one.clone()), (Read::Objects, of(&[("kind", "diagnosis")])), (Read::History, one), (Read::Objects, of(&[("kind", "outcome")])), (Read::Diff, of(&[("from", "1")]))] {
        let raw = async |token: &str| {
            let Ok(Answer::Whole(answer)) = r.admission.reads().read(read, token, &q).await else { panic!("{read:?} is not answered, or in pieces") };
            String::from_utf8(answer).expect("text")
        };
        let (ann, bob) = (raw(&r.token).await, raw(&bob).await);
        assert!(kept.iter().all(|k| ann.contains(k)) && !ann.contains("withheld"), "{read:?}: {ann}");
        assert!(none(&bob) && bob.contains("withheld"), "{read:?}: {bob}");
    }
    let told = told.to_string();
    assert!(none(&told) && !told.contains('?'), "{told}");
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
