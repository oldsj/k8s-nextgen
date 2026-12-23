//! What a tenant is told of a problem that leads to a workload it may not read. A call stays in its
//! tenant today, so no request brings one about, and views.py cannot: the diagnosis is written here
//! as its controller would write it.

use crate::rig::{Rig, folder, put, rig, seed_file, seed_of};
use crate::{about, fields, id};
use ng_admission::DecisionRow;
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
    let control = Control::new(Arc::new(Watched::new(Arc::clone(&r.store))), r.admission.clone(), Vec::new(), Vec::new(), Clocks::default()).await.expect("the runtime");
    let (views, reads) = (Views::new(control), r.admission.reads());
    let problems = async |token: &str| {
        let q = HashMap::from([("tenant".to_owned(), "root/amber".to_owned())]);
        let (status, answer) = views.problems(&reads, token, &q).await;
        assert_eq!(status, 200, "{answer}");
        answer["problems"].as_array().expect("problems").clone()
    };

    let whole = problems(&ann).await;
    assert_eq!((&whole[1]["name"], &whole[1]["facts"]["callee"], &whole[1]["cause"]["is"]), (&json!("near"), &json!("onyx"), &json!("not_known")));
    let told = problems(&bob).await;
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

/// A registry with no login lists one that asks for none. Half a login is a mistake.
#[tokio::test(flavor = "multi_thread")]
async fn a_registry_has_a_user_and_a_password_or_neither() {
    let r = new("told-registry").await;
    r.apply("root", json!([put("registry", "nas", json!({"address": "nas.example:5000"}))])).await;
    let half = r.refused(&r.token, "root", json!([put("registry", "half", json!({"address": "nas.example", "user": "ann"}))])).await;
    assert_eq!(half.0, ["P0108"], "{}", half.1);
}
