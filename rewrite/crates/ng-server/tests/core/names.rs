//! A name belongs to one route (ADR 0025): what a changeset is refused of a route, a domain, a
//! gateway, a tenant's default and a workload's port, from each side that can break it; that two
//! writers at once do not both get a name; and what a tenant learns of another's.

use crate::{about, id, new};
use crate::rig::{Rig, put, seed_file, seed_of};
use ng_admission::{Admission, DecisionRow};
use ng_authz::add_token;
use ng_crypto::{RootKey, SealKey};
use ng_memstore::MemStore;
use ng_secrets::Secrets;
use serde_json::{Value as Json, json};
use std::sync::Arc;

fn web(port: u16) -> Json {
    put("workload", "web", json!({"image": "docker.io/library/busybox:1.37", "ports": [{"port": port}]}))
}

fn route(name: &str, host: &str, more: Json) -> Json {
    let mut fields = json!({"host": host, "to": "web", "port": 80, "who": "public"});
    fields.as_object_mut().expect("fields").extend(more.as_object().expect("fields").clone());
    put("route", name, fields)
}

fn domain(name: &str, domain: &str, certificates: &str) -> Json {
    let mut fields = json!({"domain": domain, "certificates": certificates});
    if certificates == "dns-challenge" {
        fields["dns"] = json!("cloudflare");
        fields["credential"] = json!("zone");
    }
    put("domain", name, fields)
}

fn gateway(name: &str, sign_in_host: &str) -> Json {
    put("gateway", name, json!({"node": "n1", "address": "192.0.2.10", "sign_in_host": sign_in_host}))
}

fn delete(kind: &str, name: &str) -> Json {
    json!({"op": "delete", "kind": kind, "name": name})
}

/// Three domains, a gateway that signs people in and is the root's default, and tenants with a
/// workload each: `a`, `b`, and `deep` below `b`.
async fn cluster(name: &str) -> Rig<MemStore> {
    let r = new(name, seed_file()).await;
    r.apply("root", json!([
        domain("own", "example.test", "dns-challenge"),
        domain("home", "home.internal", "cluster"),
        domain("bare", "bare.test", "none"),
        gateway("edge", "sign-in.home.internal"),
        gateway("plain", ""),
        put("tenant", "a", json!({"gateway": "edge"})),
        put("tenant", "b", json!({"gateway": "edge"})),
        web(80),
    ])).await;
    r.apply("root/b", json!([put("tenant", "deep", json!({}))])).await;
    for t in ["root/a", "root/b", "root/b/deep"] {
        r.apply(t, json!([web(80)])).await;
    }
    r
}

async fn codes(r: &Rig<MemStore>, tenant: &str, changes: Json) -> Vec<String> {
    let body = json!({"tenant": tenant, "changeset": {"changes": changes}}).to_string();
    let (status, answer) = r.admission.plan(&r.token, body.as_bytes()).await;
    assert_eq!(status, 200, "{answer}");
    answer["rejections"].as_array().into_iter().flatten().map(|x| x["code"].as_str().expect("a code").to_owned()).collect()
}

#[tokio::test(flavor = "multi_thread")]
async fn a_route_is_held_to_what_is_declared() {
    let r = cluster("names-route").await;
    let own = json!({"certificate": "cluster"});
    for (tenant, change, want) in [
        ("root/a", route("r", "web.example.test", json!({})), vec![]),
        ("root/a", route("r", "web.home.internal", own.clone()), vec![]),
        ("root/a", route("r", "Web.example.test", json!({})), vec!["P0104"]),
        ("root/a", route("r", "web.example.test.", json!({})), vec!["P0104"]),
        ("root/a", route("r", "*.example.test", json!({})), vec!["P0104"]),
        ("root/a", route("r", "192.0.2.1", json!({})), vec!["P0104"]),
        ("root/a", route("r", "web.other.test", json!({})), vec!["R0201"]),
        ("root/a", route("r", "notexample.test", json!({})), vec!["R0201"]),
        ("root/a", route("r", "a.web.example.test", json!({})), vec!["R0202"]),
        ("root/a", route("r", "web.bare.test", json!({})), vec!["R0208"]),
        ("root/a", route("r", "example.test", json!({})), vec!["R0214"]),
        ("root", route("r", "example.test", json!({"gateway": "edge"})), vec![]),
        ("root/a", route("r", "web.example.test", own.clone()), vec!["R0215"]),
        ("root/a", route("r", "web.other.test", own.clone()), vec!["R0215"]),
        ("root/a", route("r", "web.home.internal", json!({})), vec!["R0216"]),
        ("root/a", route("r", "sign-in.home.internal", own), vec!["R0209"]),
        ("root/a", route("r", "web.example.test", json!({"port": 81})), vec!["R0204"]),
        ("root/a", route("r", "web.example.test", json!({"gateway": "none"})), vec!["R0206"]),
        ("root/a", route("r", "web.example.test", json!({"gateway": "plain"})), vec![]),
        ("root/a", route("r", "web.example.test", json!({"gateway": "plain", "who": "members"})), vec!["R0211"]),
        // Its own tenant names none, and the one above does. In the root nothing names any.
        ("root/b/deep", route("r", "web.example.test", json!({"who": "members"})), vec![]),
        ("root", route("r", "web.example.test", json!({})), vec!["R0206"]),
    ] {
        assert_eq!(codes(&r, tenant, json!([change])).await, want, "{tenant} {change}");
    }
    let two = json!([route("r", "web.example.test", json!({})), route("s", "web.example.test", json!({}))]);
    assert_eq!(codes(&r, "root/a", two).await, ["R0203", "R0203"]);
}

/// The same rules from the other side: what a route rests on goes, or changes.
#[tokio::test(flavor = "multi_thread")]
async fn what_a_route_rests_on_stays() {
    let r = cluster("names-rests").await;
    r.apply("root/a", json!([route("r", "web.example.test", json!({}))])).await;
    r.apply("root/b/deep", json!([route("late", "late.home.internal", json!({"certificate": "cluster", "to": "later"}))])).await;
    for (tenant, changes, want) in [
        ("root", json!([delete("domain", "own")]), vec!["R0407"]),
        ("root", json!([delete("domain", "bare")]), vec![]),
        ("root", json!([domain("own", "example.test", "none")]), vec!["R0408"]),
        ("root", json!([domain("own", "other.test", "dns-challenge")]), vec!["R0408"]),
        // The tenant's route would be the apex of the new one.
        ("root", json!([domain("inner", "web.example.test", "dns-challenge")]), vec!["R0408"]),
        ("root", json!([delete("domain", "own"), domain("again", "example.test", "dns-challenge")]), vec![]),
        // A route that asks for the cluster's certificate, and the gateway's sign-in host.
        ("root", json!([delete("domain", "home")]), vec!["R0407"]),
        ("root", json!([domain("more", "example.test", "dns-challenge")]), vec!["R0406"]),
        ("root", json!([domain("more", "Example.test", "dns-challenge")]), vec!["P0104"]),
        ("root", json!([domain("more", "more.internal", "cluster")]), vec!["P0104"]),
        ("root", json!([put("domain", "more", json!({"domain": "more.test"}))]), vec!["R0404", "R0404"]),
        ("root", json!([put("domain", "more", json!({"domain": "more.test", "certificates": "none", "records": "dns", "dns": "cloudflare"}))]), vec!["R0404"]),
        ("root", json!([put("domain", "more", json!({"domain": "more.test", "certificates_dns": "rfc2136", "certificates_credential": "zone", "dns_server": "192.0.2.53"}))]), vec!["R0405"]),
        ("root", json!([delete("domain", "home"), domain("more", "more.test", "cluster")]), vec!["P0104", "R0407"]),
        ("root", json!([gateway("plain", "web.example.test")]), vec!["R0702"]),
        ("root", json!([gateway("plain", "sign-in.home.internal")]), vec!["P0104"]),
        ("root", json!([gateway("plain", "Sign-in.example.test")]), vec!["P0104"]),
        ("root", json!([gateway("plain", "sign-in.other.test")]), vec!["R0701"]),
        ("root", json!([gateway("plain", "example.test")]), vec!["R0701"]),
        ("root", json!([gateway("plain", "sign-in.bare.test")]), vec!["R0701"]),
        ("root", json!([gateway("plain", "sign-in.example.test")]), vec![]),
        ("root", json!([put("tenant", "a", json!({}))]), vec!["R0206"]),
        ("root", json!([put("tenant", "a", json!({"gateway": "none"}))]), vec!["R0206"]),
        ("root", json!([put("tenant", "a", json!({"gateway": "plain"}))]), vec![]),
        // The route is two tenants below the one that names its gateway.
        ("root", json!([put("tenant", "b", json!({}))]), vec!["R0206"]),
        ("root/a", json!([web(81)]), vec!["R0204"]),
        ("root/a", json!([web(81), route("r", "web.example.test", json!({"port": 81}))]), vec![]),
        ("root/b/deep", json!([put("workload", "later", json!({"image": "docker.io/library/busybox:1.37", "ports": [{"port": 81}]}))]), vec!["R0204"]),
    ] {
        assert_eq!(codes(&r, tenant, changes.clone()).await, want, "{tenant} {changes}");
    }
    // A name is free once its route is gone, and once it has moved.
    r.apply("root/a", json!([route("r", "moved.example.test", json!({}))])).await;
    r.apply("root/b", json!([route("r", "web.example.test", json!({}))])).await;
    r.apply("root/a", json!([delete("route", "r")])).await;
    r.apply("root/b", json!([route("s", "moved.example.test", json!({}))])).await;
}

/// Groups are a provider's to name, so a route that has them needs one, and there is one at most.
#[tokio::test(flavor = "multi_thread")]
async fn a_route_for_groups_needs_the_one_provider() {
    let r = cluster("names-groups").await;
    let secrets = Secrets::open(None, SealKey::new(&RootKey::parse(&"5a".repeat(32)).expect("a root key")).expect("a key")).expect("values held in memory");
    r.admission.keep_values(secrets.vault()).await.expect("the values");
    let body = json!({"tenant": "root", "name": "client", "request_id": "00000000-0000-7000-8000-000000000001", "set": {"value": "aGVsZA=="}}).to_string();
    assert_eq!(secrets.change(&r.admission, &r.token, body.as_bytes(), false).await.0, 200);
    let provider = |name: &str, issuer: &str| put("identity_provider", name, json!({"issuer": issuer, "client_id": "gateway", "client_secret": "client"}));
    let house = provider("house", "https://id.example.test");
    let friends = |who: &str, groups: Json| route("r", "web.example.test", json!({"who": who, "groups": groups}));

    assert_eq!(codes(&r, "root/a", json!([friends("signed-in", json!(["friends"]))])).await, ["R0210"]);
    assert_eq!(codes(&r, "root", json!([provider("a", "http://id.example.test")])).await, ["P0104"]);
    assert_eq!(codes(&r, "root", json!([house, provider("other", "https://other.example.test")])).await, ["R0605", "R0605"]);
    // Whoever declares a provider is told of the routes that it opens to all of its accounts.
    let opens = async |changes: Json| {
        let body = json!({"tenant": "root", "changeset": {"changes": changes}}).to_string();
        let plan = r.admission.plan(&r.token, body.as_bytes()).await.1;
        plan["notes"].as_array().into_iter().flatten().find(|n| n["code"] == "opens").map(|n| n["facts"]["routes"].clone())
    };
    assert_eq!(opens(json!([house])).await, None);
    r.apply("root/a", json!([route("all", "all.example.test", json!({"who": "signed-in"})), route("some", "some.example.test", json!({"who": "members"}))])).await;
    assert_eq!(opens(json!([house, route("new", "new.example.test", json!({"who": "signed-in", "gateway": "edge"}))])).await, Some(json!(2)));
    r.apply("root", json!([house])).await;
    assert_eq!(opens(json!([provider("house", "https://id.example.test"), route("new", "new.example.test", json!({"who": "signed-in", "gateway": "edge"}))])).await, None);
    assert_eq!(opens(json!([provider("house", "https://other.example.test")])).await, Some(json!(1)));
    let many: Vec<String> = (0..65).map(|n| format!("g{n}")).collect();
    for (change, want) in [
        (friends("signed-in", json!(["friends"])), vec![]),
        (friends("signed-in", json!([])), vec![]),
        (friends("public", json!(["friends"])), vec!["P0524"]),
        (friends("members", json!(["friends"])), vec!["P0524"]),
        (friends("signed-in", json!([""])), vec!["P0104"]),
        (friends("signed-in", json!(["friends "])), vec!["P0104"]),
        (friends("signed-in", json!(many)), vec!["P0104"]),
    ] {
        assert_eq!(codes(&r, "root/a", json!([change])).await, want, "{change}");
    }
    r.apply("root/a", json!([friends("signed-in", json!(["friends"]))])).await;
    for (changes, want) in [
        (json!([provider("other", "https://other.example.test")]), vec!["R0605"]),
        (json!([delete("identity_provider", "house")]), vec!["R0210"]),
        (json!([delete("identity_provider", "house"), provider("other", "https://other.example.test")]), vec![]),
    ] {
        assert_eq!(codes(&r, "root", changes.clone()).await, want, "{changes}");
    }
    r.apply("root/a", json!([delete("route", "r")])).await;
    assert_eq!(codes(&r, "root", json!([delete("identity_provider", "house")])).await, [""; 0]);
}

/// A host is not left to a domain that has no certificate yet, and a domain does not go before its
/// DNS records.
#[tokio::test(flavor = "multi_thread")]
async fn a_domain_goes_once_nothing_rests_on_it() {
    let r = cluster("names-moves").await;
    r.apply("root", json!([route("r", "in.example.test", json!({"gateway": "edge"}))])).await;
    let wrote = async |n: u8, controller: &str, domain: &str, kind: &str, fields: Json| {
        let Json::Object(fields) = fields else { panic!("fields are an object") };
        let row = DecisionRow::Insert { id: id(n), kind: kind.into(), name: format!("{domain}-{n}"), about: None, fields };
        let d = about(&r, controller, &r.row("root", "domain", domain).await, vec![row]).await;
        r.admission.decide(&d).await.expect("a decision");
    };
    let issued = |object: &str, domain: &str| json!({"domain": object, "names": [domain, format!("*.{domain}")], "chain": "x", "key_secret": "tls", "key_version": 1});
    wrote(1, "certificates", "own", "certificate", issued("own", "example.test")).await;
    r.apply("root", json!([domain("inner", "in.example.test", "dns-challenge")])).await;
    assert_eq!(codes(&r, "root", json!([delete("domain", "own")])).await, ["R0409"]);
    assert_eq!(codes(&r, "root", json!([domain("own", "other.test", "dns-challenge")])).await, ["R0409"]);
    assert_eq!(codes(&r, "root", json!([domain("own", "example.test", "none")])).await, ["R0409"]);
    let elsewhere = json!({"domain": "example.test", "dns": "cloudflare", "credential": "zone", "directory": "https://acme.example/directory"});
    assert_eq!(codes(&r, "root", json!([put("domain", "own", elsewhere)])).await, [""; 0], "it keeps what it has until the next");
    wrote(2, "certificates", "inner", "certificate", issued("inner", "in.example.test")).await;
    assert_eq!(codes(&r, "root", json!([delete("domain", "own")])).await, [""; 0]);
    assert_eq!(codes(&r, "root", json!([delete("domain", "inner")])).await, [""; 0]);
    let record = json!({"domain": "inner", "host": "in.example.test", "type": "A", "value": "192.0.2.10", "ttl": 300, "zone": "example.test", "status": "kept"});
    wrote(3, "records", "inner", "dns_record", record).await;
    assert_eq!(codes(&r, "root", json!([delete("domain", "inner")])).await, ["P0410"]);
    // Nor does what its records are changed with go before them, whichever half names it.
    let half = |more: Json| {
        let mut fields = json!({"domain": "in.example.test", "certificates_dns": "cloudflare", "certificates_credential": "zone"});
        fields.as_object_mut().expect("fields").extend(more.as_object().expect("fields").clone());
        json!([put("domain", "inner", fields)])
    };
    for (more, want) in [
        (json!({}), vec!["P0410"]),
        (json!({"dns": "cloudflare"}), vec!["P0410"]),
        (json!({"records_credential": "zone"}), vec!["P0410"]),
        (json!({"records_dns": "cloudflare", "records_credential": "zone"}), vec![]),
        (json!({"dns": "cloudflare", "credential": "zone"}), vec![]),
    ] {
        assert_eq!(codes(&r, "root", half(more.clone())).await, want, "{more}");
    }
    assert_eq!(codes(&r, "root", json!([put("domain", "own", json!({"domain": "example.test", "certificates_dns": "cloudflare", "certificates_credential": "zone"}))])).await, [""; 0], "it has no records");
}

/// Each writer's plan was right when it was made. One gets the name, and admission opened again on
/// the store, which reads the routes from its log, still knows whose it is.
#[tokio::test(flavor = "multi_thread")]
async fn two_at_once_do_not_both_get_a_name() {
    let r = cluster("names-race").await;
    let open = async || Admission::open_with(Arc::clone(&r.store), Arc::clone(&r.auth), seed_of(&seed_file())).await.expect("admission");
    let again = open().await;
    for n in 0..20 {
        let host = format!("h{n}.example.test");
        let ask = |tenant: &str| json!({"tenant": tenant, "changeset": {"changes": [route(&format!("r{n}"), &host, json!({}))]}}).to_string();
        let (a, b) = (ask("root/a"), ask("root/b"));
        // Two admissions on one store, so that no queue puts one before the other.
        let (one, two) = tokio::join!(r.admission.apply(&r.token, a.as_bytes()), again.apply(&r.token, b.as_bytes()));
        let mut got = [one.0, two.0];
        got.sort_unstable();
        assert_eq!(got, [200, 409], "{one:?} {two:?}");
        let lost = if one.0 == 409 { one.1 } else { two.1 };
        assert_eq!(lost["rejections"][0]["code"], "R0203", "{lost}");
    }
    let body = json!({"tenant": "root/b/deep", "changeset": {"changes": [route("r", "h0.example.test", json!({}))]}}).to_string();
    let late = open().await.apply(&r.token, body.as_bytes()).await;
    assert_eq!((late.0, &late.1["rejections"][0]["code"]), (409, &json!("R0203")), "{}", late.1);
}

/// Whoever may not read a tenant gets the same bytes whichever one has the name, and none of the
/// root's names.
#[tokio::test(flavor = "multi_thread")]
async fn a_stranger_learns_that_a_name_is_taken_and_no_more() {
    let r = cluster("names-stranger").await;
    let bob = add_token(&r.tokens, "bob", "admin", "root/a", "never", None).expect("a token");
    r.admission.enrol().await.expect("bob enrolled");
    let asks = async |token: &str, host: &str| {
        let body = json!({"tenant": "root/a", "changeset": {"changes": [route("mine", host, json!({}))]}}).to_string();
        let (planned, mut plan) = r.admission.plan(token, body.as_bytes()).await;
        plan.as_object_mut().expect("a plan").remove("read_at");
        let (applied, answer) = r.admission.apply(token, body.as_bytes()).await;
        (planned, plan.to_string(), applied, answer.to_string())
    };
    let host = "taken.example.test";
    let mut told = Vec::new();
    for (tenant, name) in [("root/b", "secretive"), ("root/b/deep", "other"), ("root", "third")] {
        r.apply(tenant, json!([route(name, host, json!({"gateway": "edge"}))])).await;
        let (strange, ann) = (asks(&bob, host).await, asks(&r.token, host).await);
        assert_eq!((strange.0, strange.2), (200, 409));
        assert!(strange.1.contains("R0203") && strange.1.contains("a route in another tenant"), "{}", strange.1);
        assert!(ann.1.contains(&format!("route {name} of tenant {tenant}")), "{}", ann.1);
        told.push(strange);
        r.apply(tenant, json!([delete("route", name)])).await;
    }
    assert!(told.windows(2).all(|w| w[0] == w[1]), "{told:?}");

    // What the root has is not listed, and nothing says whether a gateway is there.
    for (host, code, hidden) in [("web.other.test", "R0201", "home.internal"), ("web.bare.test", "R0208", "domain bare "), ("sign-in.home.internal", "R0209", "edge")] {
        let (strange, ann) = (asks(&bob, host).await, asks(&r.token, host).await);
        for (_, plan, _, answer) in [&strange, &ann] {
            assert!(plan.contains(code) && answer.contains(code), "{host}: {plan} {answer}");
        }
        assert!(!strange.1.contains(hidden) && !strange.3.contains(hidden), "{host}: {}", strange.3);
    }
    let named = async |gateway: &str| {
        let body = json!({"tenant": "root/a", "changeset": {"changes": [route("mine", "free.example.test", json!({"gateway": gateway, "who": "members"}))]}}).to_string();
        let mut plan = r.admission.plan(&bob, body.as_bytes()).await.1;
        for gone in ["read_at", "diff_hash"] {
            plan.as_object_mut().expect("a plan").remove(gone);
        }
        plan.to_string().replace(gateway, "GATEWAY")
    };
    let (there, plain, not) = (named("edge").await, named("plain").await, named("none").await);
    assert!(there == plain && there == not && !there.contains("rejections\":[{"), "{there} {plain} {not}");
}
