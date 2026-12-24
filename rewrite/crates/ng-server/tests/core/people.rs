//! Who may let a browser in by a code, and the end of a person's right (ADR 0025), on both stores:
//! what goes with it, that it comes by itself, and that nothing in the store makes another person's
//! request or a start fail for it. The tests of an end write their sign-ins past admission, for
//! whom and until when they like.

use crate::about;
use crate::golden::member;
use crate::rig::{Rig, folder, put, rig, seed_file, seed_of};
use ng_admission::{Admission, DecisionRow};
use ng_authz::{Auth, Catalog, add_token, remove_token, time_ms};
use ng_crypto::{RootKey, SealKey};
use ng_kinds::{Value, insert_fields};
use ng_memstore::MemStore;
use ng_model::{Body, Budget, Committed, Fields, Gen, Id, Index, Obligation, Op, Page, Proposal, Ref, RefSet, Row, RowOp, State, Verdict, Vouch};
use ng_secrets::Secrets;
use ng_storeapi::{Reader, Store, StoreError};
use serde_json::{Value as Json, json};
use std::path::Path;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// Each of these on the store in memory and on one on disk.
macro_rules! on_both {
    ($($name:ident),+) => {
        mod memory {
            $(#[tokio::test(flavor = "multi_thread")]
            async fn $name() {
                let dir = super::folder(concat!("people-memory-", stringify!($name)));
                super::$name(super::rig(super::Arc::new(super::MemStore::new()), &dir, super::seed_of(&super::seed_file())).await).await;
            })+
        }
        mod disk {
            $(#[tokio::test(flavor = "multi_thread")]
            async fn $name() {
                let dir = super::folder(concat!("people-disk-", stringify!($name)));
                std::fs::create_dir_all(&dir).expect("a folder");
                let store = super::member(&dir.join("store")).await;
                super::$name(super::rig(super::Arc::new(store.clone()), &dir, super::seed_of(&super::seed_file())).await).await;
                store.stop().await.expect("a clean stop");
                std::fs::remove_dir_all(&dir).expect("the folder");
            })+
        }
    };
}

on_both!(
    a_person_lets_in_one_browser_as_themselves,
    a_person_is_signed_in_at_so_many_browsers,
    whom_a_provider_vouches_for_is_nobody_here,
    who_is_removed_ends_whole,
    an_end_comes_with_nobody_asking,
    nothing_refers_to_what_ends_with_a_token,
    what_an_older_store_refers_to_holds_up_nobody,
    a_name_that_is_taken_holds_up_nobody,
    one_controller_ends_a_sign_in
);

fn sid(answer: &Json) -> Id {
    answer["id"].as_str().and_then(ng_authz::parse_id).unwrap_or_else(|| panic!("an identity: {answer}"))
}

/// The code an answer refuses with.
fn why((status, answer): &(u16, Json)) -> &str {
    assert_ne!(*status, 200, "{answer}");
    answer["code"].as_str().or(answer["rejections"][0]["code"].as_str()).expect("a code")
}

/// A person by a token of their own on the root, a reader too, and nobody else. The code opens one
/// browser once, and comes back in no answer.
async fn a_person_lets_in_one_browser_as_themselves<S: Store>(r: Rig<S>) {
    r.apply("root", json!([put("tenant", "a", json!({}))])).await;
    let line = |name: &str, role: &str, tenant: &str, ends: &str, agent| add_token(&r.tokens, name, role, tenant, ends, agent).expect("a token");
    let bob = line("bob", "reader", "root", "never", None);
    // Of two lines the later end counts, and an agent's does not.
    let (short, _) = (line("carol", "reader", "root", "1h", None), line("carol", "admin", "root/a", "2h", None));
    line("carol", "reader", "root", "never", Some("bot"));
    served(&r).await;
    let new = || Id(ng_crypto::random().expect("bytes"));
    let admit = async |token: &str, code: &str| r.admission.admit_sign_in(token, code.into(), new(), false).await;

    let before = r.digest().await;
    let below = line("dave", "admin", "root/a", "never", None);
    let agent = line("ann", "admin", "root", "never", Some("bot"));
    r.admission.admit(&below).await.expect("enrolled");
    let with = r.digest().await;
    assert_ne!(with, before, "the two are enrolled");
    for (who, want) in [(&below, "A0101"), (&agent, "A0101"), (&"nobody".to_owned(), "A0100")] {
        assert_eq!(why(&admit(who, "ABCDEFGH").await), want);
        assert_eq!(why(&r.admission.admit_sign_in(who, "ABCDEFGH".into(), new(), true).await), want, "a plan tells who may not do it as much");
        assert_eq!(why(&r.admission.end_sign_in(who, new(), new()).await), want);
    }
    for wrong in ["", "QWERTYU", "QWERTYUPA", "QWERTYU0", "QWERTYUÉ"] {
        let refused = admit(&bob, wrong).await;
        assert_eq!(why(&refused), "P0104");
        assert!(wrong.is_empty() || !refused.1.to_string().contains(wrong), "{}", refused.1);
    }
    let planned = r.admission.admit_sign_in(&bob, "ABCDEFGH".into(), new(), true).await;
    assert_eq!((planned.0, &planned.1["person"], &planned.1["live"], &planned.1["id"]), (200, &json!("bob"), &json!(1), &Json::Null));
    assert_eq!(r.digest().await, with, "a refusal or a plan wrote something");

    let request = new();
    let (status, made) = r.admission.admit_sign_in(&bob, "abcd-efgh".into(), request, false).await;
    assert_eq!((status, &made["person"]), (200, &json!("bob")), "{made}");
    let again = r.admission.admit_sign_in(&bob, "abcd-efgh".into(), request, false).await.1;
    assert_eq!((&again["id"], &again["replayed"]), (&made["id"], &json!(true)));
    assert_eq!(why(&r.admission.admit_sign_in(&bob, "HGFEDCBA".into(), request, false).await), "P0701");
    let row = r.reader().await.get(sid(&made)).expect("a read").expect("the sign-in");
    assert_eq!(row.writer, r.row("root", "actor", "bob").await.id);
    for (who, plan) in [(&r.token, false), (&bob, true)] {
        let refused = r.admission.admit_sign_in(who, "ABCDEFGH".into(), new(), plan).await;
        assert_eq!(why(&refused), "P0408", "a code was admitted twice");
        assert!(!refused.1.to_string().contains("ABCDEFGH"), "{}", refused.1);
    }

    // The end is the earlier of 12 hours and that of the person's own lines.
    let now = r.store.now().0;
    let lasts = |a: &Json| (a["ends"].as_i64().expect("an end") - now + 30_000) / 60_000;
    let carols = admit(&short, "HGFEDCBA").await.1;
    assert_eq!((lasts(&made), lasts(&carols)), (720, 120));

    // Each ends their own, and an administrator of the root anyone's.
    assert_eq!(why(&r.admission.end_sign_in(&bob, sid(&carols), new()).await), "P0401");
    let below = line("erin", "admin", "root/a", "never", None);
    line("erin", "reader", "root", "never", None);
    assert_eq!(why(&r.admission.end_sign_in(&below, sid(&carols), new()).await), "A0101", "an administrator below the root");
    assert_eq!(r.admission.end_sign_in(&r.token, sid(&carols), new()).await.0, 200);
    let ann = r.row("root", "actor", "ann").await.id;
    assert_eq!(why(&r.admission.end_sign_in(&r.token, ann, new()).await), "P0205", "what is no sign-in");
    assert_eq!(r.admission.end_sign_in(&bob, sid(&made), new()).await.0, 200);
    assert_eq!(stands(&r, &row).await.0, State::Retired);
    assert_eq!(why(&r.admission.end_sign_in(&bob, sid(&made), new()).await), "P0205");
    assert_eq!(admit(&bob, "ABCDEFGH").await.0, 200, "the code of one that has ended is any other");
}

async fn a_person_is_signed_in_at_so_many_browsers<S: Store>(r: Rig<S>) {
    let bob = person(&r.tokens, "bob", "never");
    served(&r).await;
    let letter = |n: usize| char::from(ng_model::CODE_LETTERS[n]);
    let code = |n: usize| format!("AAAAAA{}{}", letter(n / 31), letter(n % 31));
    let admit = async |token: &str, n: usize| r.admission.admit_sign_in(token, code(n), Id(ng_crypto::random().expect("bytes")), false).await;
    let mut first = Json::Null;
    for n in 0..64 {
        let (status, made) = admit(&bob, n).await;
        assert_eq!((status, &made["live"]), (200, &json!(n + 1)), "{made}");
        first = if n == 0 { made } else { first };
    }
    assert_eq!(why(&admit(&bob, 64).await), "Q0105");
    assert_eq!(admit(&r.token, 64).await.0, 200, "another person's are their own");
    assert_eq!(r.admission.end_sign_in(&bob, sid(&first), Id(ng_crypto::random().expect("bytes"))).await.0, 200);
    assert_eq!(admit(&bob, 65).await.0, 200);
}

/// A sign-in by an identity provider is of its issuer's subject, and of no person here whatever name
/// comes with it. It has bounds of its own, and it ends by whoever administers the root.
async fn whom_a_provider_vouches_for_is_nobody_here<S: Store>(mut r: Rig<S>) {
    const ISSUER: &str = "https://id.example.test";
    let bob = person(&r.tokens, "bob", "never");
    served(&r).await;
    let secrets = Secrets::open(None, SealKey::new(&RootKey::parse(&"5a".repeat(32)).expect("a root key")).expect("a key")).expect("values held in memory");
    r.admission.keep_values(secrets.vault()).await.expect("the values");
    let new = || Id(ng_crypto::random().expect("bytes"));
    let body = json!({"tenant": "root", "name": "client", "request_id": "00000000-0000-7000-8000-000000000001", "set": {"value": "aGVsZA=="}}).to_string();
    assert_eq!(secrets.change(&r.admission, &r.token, body.as_bytes(), false).await.0, 200);
    r.apply("root", json!([put("identity_provider", "house", json!({"issuer": ISSUER, "client_id": "gateway", "client_secret": "client", "signed_in_for": "1h"}))])).await;
    let provider = r.row("root", "identity_provider", "house").await;

    let begun = Mutex::default();
    let who = |subject: &str| Vouch { provider: provider.id, issuer: ISSUER.into(), subject: subject.into(), name: "bob".into(), groups: vec!["friends".into()] };
    let first = r.admission.sign_in_by(who("1"), &begun).await.expect("signed in");
    let row = r.reader().await.get(first).expect("a read").expect("the sign-in");
    assert_eq!(row.writer, r.row("root", "actor", "release").await.id);
    assert!(r.reader().await.refs_from(row.id).expect("a read").is_empty(), "it refers to somebody");
    assert_eq!(why(&r.admission.end_sign_in(&bob, first, new()).await), "P0401", "bob of the token file is someone else");
    // As long as is declared, and 12 hours at the most.
    let lasts = async |id: Id| {
        let rd = r.reader().await;
        let c = Catalog::open(&rd).expect("the catalog");
        let row = rd.get(id).expect("a read").expect("the sign-in");
        let def = c.kind_of(&row).expect("its kind").1;
        let at = |name: &str| def.read(def.field(name).expect("the field"), row.fields.get(&def.field(name).expect("the field").id));
        let ms = |name: &str| if let Value::Str(t) = at(name) { time_ms(&t).expect("a time") } else { panic!("{name} is no text") };
        (ms("ends") - ms("made")) / 60_000
    };
    assert_eq!(lasts(first).await, 60);

    // With another issuer than is declared, or for what is no provider.
    let digest = r.digest().await;
    for wrong in [Vouch { issuer: "https://id.example.test/".into(), ..who("1") }, Vouch { provider: row.id, ..who("1") }] {
        assert_eq!(r.admission.sign_in_by(wrong, &begun).await.expect_err("refused").code, "P0205");
    }
    assert_eq!(r.digest().await, digest);

    // Who is removed here takes none of it, and neither does a start.
    remove_token(&r.tokens, &bob).expect("removed");
    served(&r).await;
    again(&mut r).await;
    r.admission.keep_values(secrets.vault()).await.expect("the values");
    served(&r).await;
    assert_eq!(stands(&r, &row).await.0, State::Live);

    assert_eq!(r.admission.end_sign_in(&r.token, first, new()).await.0, 200);
    assert_eq!(stands(&r, &row).await.0, State::Retired);
    for n in 1..20 {
        r.admission.sign_in_by(who("1"), &begun).await.unwrap_or_else(|e| panic!("sign-in {n}: {}", e.message));
    }
    assert_eq!(r.admission.sign_in_by(who("1"), &begun).await.expect_err("too many").code, "Q0105", "within an hour, one of them ended");
    r.admission.sign_in_by(who("2"), &begun).await.expect("another person's are their own");
    // The count of an hour starts again with the control plane. That of the store does not.
    for n in 0..64 {
        let made = r.admission.sign_in_by(who("1"), &Mutex::default()).await;
        assert_eq!(made.is_ok(), n < 45, "with {n} more: {:?}", made.err().map(|e| e.code));
    }
}

fn person(tokens: &Path, name: &str, expires: &str) -> String {
    add_token(tokens, name, "reader", "root", expires, None).expect("a token")
}

/// Writes an object of a root kind that refers to one row, as ann and with no rule asked: a sign-in,
/// or what a store of an earlier release may hold.
async fn refers<S: Store>(r: &Rig<S>, kind: &str, name: &str, field: &str, to: &Row, more: &[(&str, &str)]) -> Row {
    let id = Id(ng_crypto::random().expect("random bytes"));
    let ann = r.row("root", "actor", "ann").await.id;
    let (proposal, base) = {
        let rd = r.reader().await;
        let c = Catalog::open(&rd).expect("the catalog");
        let k = c.kind_row(c.root, kind).expect("a read").expect("the kind");
        let def = c.def(&k).expect("its definition");
        let mut values = vec![(field, Value::Str(to.name.clone()))];
        values.extend(more.iter().map(|(f, v)| (*f, Value::Str((*v).into()))));
        let row = RowOp {
            op: Op::Insert, id, tenant: c.root, kind: k.id, kind_rev: k.rev, class: def.class, name: name.into(), rev: 1, prev: 0,
            writer: ann, target: None, set: insert_fields(&def, &values), old: Fields::new(),
        };
        let one = Ref { pos: 0, kind: to.kind, tenant: c.root, name: to.name.clone(), target: Some(to.id), obligation: Obligation::Dependency };
        let refs = vec![RefSet { from: id, field: def.field(field).expect("the field").id, refs: vec![one] }];
        let point = rd.point();
        let body = Body::Decision { id, target: None, reason: "a test".into(), read_at: point.index, reads: Vec::new(), declared: 0 };
        (Proposal { base: Some(point.change), generation: Gen(1), tenant: c.root, actor: ann, body, request: None, rows: vec![row], refs }, point)
    };
    let done = r.store.commit(proposal).await.expect("a commit");
    assert_eq!(done.verdict, Verdict::Applied, "{base:?}");
    r.row("root", kind, name).await
}

async fn signs_in<S: Store>(r: &Rig<S>, name: &str, who: &str) -> Row {
    let person = r.row("root", "actor", who).await;
    refers(r, "sign_in", name, "person", &person, &[("code", "none"), ("made", "0"), ("ends", "0")]).await
}

/// The grants of an actor.
async fn grants<S: Store>(r: &Rig<S>, actor: &Row) -> Vec<Row> {
    let rd = r.reader().await;
    let c = Catalog::open(&rd).expect("the catalog");
    let k = c.kind_row(c.root, "grant").expect("a read").expect("the kind");
    let all = rd.list(c.root, k.id, Page { after: None, limit: 1000 }).expect("a list").items;
    all.into_iter().filter(|g| g.name.contains(&ng_authz::id_text(actor.id))).collect()
}

/// The state of a row, and the entry that left it so.
async fn stands<S: Store>(r: &Rig<S>, row: &Row) -> (State, Index) {
    let now = r.reader().await.get(row.id).expect("a read").expect("a row that was there");
    (now.state, now.index)
}

/// A person who may still ask is answered.
async fn served<S: Store>(r: &Rig<S>) {
    let asked = r.admission.admit(&r.token).await;
    assert!(asked.is_ok(), "ann has done nothing and is refused: {asked:?}");
    r.apply("root", json!([put("tenant", "a", json!({"description": ng_authz::id_text(Id(ng_crypto::random().expect("bytes")))}))])).await;
}

/// Admission opened again on the store and the file as they are.
async fn again<S: Store>(r: &mut Rig<S>) {
    r.auth = Arc::new(Auth::open(&r.tokens).expect("the token file"));
    r.admission = Admission::open_with(Arc::clone(&r.store), Arc::clone(&r.auth), seed_of(&seed_file())).await.expect("a start");
}

/// Someone signed in whose token is taken out: actor, grant and sign-ins go in one entry, and
/// nobody else's request knows of it.
async fn who_is_removed_ends_whole<S: Store>(mut r: Rig<S>) {
    let (bob, more) = (person(&r.tokens, "bob", "never"), person(&r.tokens, "bob", "never"));
    served(&r).await;
    let actor = r.row("root", "actor", "bob").await;
    let own = [signs_in(&r, "s1", "bob").await, signs_in(&r, "s2", "bob").await];
    let anns = signs_in(&r, "s3", "ann").await;
    let granted = grants(&r, &actor).await;
    assert_eq!(granted.len(), 1);
    again(&mut r).await;

    remove_token(&r.tokens, &more).expect("removed");
    served(&r).await;
    assert_eq!(stands(&r, &own[0]).await.0, State::Live, "a line of bob's is left");

    remove_token(&r.tokens, &bob).expect("removed");
    served(&r).await;
    let (state, at) = stands(&r, &actor).await;
    assert_eq!(state, State::Retired);
    for row in own.iter().chain(&granted) {
        assert_eq!(stands(&r, row).await, (State::Retired, at), "{}", row.name);
    }
    assert_eq!(stands(&r, &anns).await.0, State::Live);
    again(&mut r).await;
    served(&r).await;
}

/// Waits until a row has ended, and asks admission nothing.
async fn ended<S: Store>(r: &Rig<S>, row: &Row) -> Index {
    let since = Instant::now();
    loop {
        match stands(r, row).await {
            (State::Retired, at) => return at,
            (State::Live | State::Retiring, _) => assert!(since.elapsed() < Duration::from_secs(10), "{} is still there", row.name),
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

/// A line that runs out takes the grant and the sign-ins and leaves the person, who may be given
/// another. One that is taken out takes the person too. Nobody asks anything meanwhile.
async fn an_end_comes_with_nobody_asking<S: Store>(r: Rig<S>) {
    let carol = person(&r.tokens, "carol", "never");
    person(&r.tokens, "bob", "3s");
    served(&r).await;
    let (bobs, carols) = (r.row("root", "actor", "bob").await, r.row("root", "actor", "carol").await);
    let (first, second) = (signs_in(&r, "s1", "bob").await, signs_in(&r, "s2", "carol").await);
    let look = tokio::spawn(r.admission.clone().keep_enrolled());

    let at = ended(&r, &first).await;
    let now = r.reader().await;
    assert_eq!(now.get(bobs.id).expect("a read").map(|a| a.state), Some(State::Live));
    drop(now);
    assert!(grants(&r, &bobs).await.is_empty());
    assert_eq!(stands(&r, &second).await.0, State::Live);

    remove_token(&r.tokens, &carol).expect("removed");
    let then = ended(&r, &second).await;
    assert_eq!(stands(&r, &carols).await, (State::Retired, then));
    // Two entries of enrollment in all this time, and none at rest.
    tokio::time::sleep(Duration::from_millis(2500)).await;
    assert_eq!((then.0 - at.0, r.reader().await.point().change), (1, then));
    look.abort();
}

const BADGE: &str = "badge";

/// A kind of the root's own that refers to each of what a token's end takes.
async fn badges<S: Store>(r: &Rig<S>) {
    let of = |id: u32, kind: &str| json!({"id": id, "name": format!("to-{kind}").replace(['-', '_'], ""), "type": {"base": "ref", "ref": kind}});
    let fields = json!({"class": "declared", "fields": [of(1, "actor"), of(2, "grant"), of(3, "sign_in")]});
    r.apply("root", json!([put("kind", BADGE, fields)])).await;
}

async fn nothing_refers_to_what_ends_with_a_token<S: Store>(r: Rig<S>) {
    badges(&r).await;
    let ann = r.row("root", "actor", "ann").await;
    let grant = grants(&r, &ann).await.remove(0).name;
    signs_in(&r, "s1", "ann").await;
    // Whether there is one of the name or not: a reference that waits holds what takes the name.
    for (field, name) in [("toactor", "ann"), ("toactor", "nobody"), ("togrant", &grant), ("togrant", "none"), ("tosignin", "s1"), ("tosignin", "s2")] {
        let badge = put(BADGE, "b", json!({field: name}));
        assert_eq!(r.refused(&r.token, "root", json!([badge])).await.0, ["P0402"], "{field}: {name}");
    }
    r.apply("root", json!([put(BADGE, "b", json!({}))])).await;
}

async fn what_an_older_store_refers_to_holds_up_nobody<S: Store>(mut r: Rig<S>) {
    badges(&r).await;
    let (bob, carol) = (person(&r.tokens, "bob", "never"), person(&r.tokens, "carol", "never"));
    served(&r).await;
    let (bobs, carols) = (r.row("root", "actor", "bob").await, r.row("root", "actor", "carol").await);
    let granted = grants(&r, &bobs).await.remove(0);
    let (kept, free, other) = (signs_in(&r, "s1", "bob").await, signs_in(&r, "s2", "bob").await, signs_in(&r, "s3", "carol").await);
    for (name, field, to) in [("b1", "toactor", &bobs), ("b2", "togrant", &granted), ("b3", "tosignin", &kept)] {
        refers(&r, BADGE, name, field, to, &[]).await;
    }
    again(&mut r).await;
    served(&r).await;

    for t in [&bob, &carol] {
        remove_token(&r.tokens, t).expect("removed");
    }
    served(&r).await;
    for gone in [&carols, &other, &free] {
        assert_eq!(stands(&r, gone).await.0, State::Retired, "{}", gone.name);
    }
    for stays in [&bobs, &granted, &kept] {
        assert_eq!(stands(&r, stays).await.0, State::Live, "{}", stays.name);
    }
    let rd = r.reader().await;
    let c = Catalog::open(&rd).expect("the catalog");
    let now = c.get(bobs.id).expect("a read").expect("the actor");
    let lines = Catalog::values(&c.kind_of(&now).expect("its kind").1, &now).into_iter().find(|(_, name, _)| name == "lines").expect("its lines").2;
    assert_eq!(lines, Value::Map(Default::default()), "a line of who has none");
    let at = rd.point().index;
    drop(rd);
    for _ in 0..5 {
        r.admission.admit(&r.token).await.expect("ann");
    }
    assert_eq!(r.reader().await.point().index, at, "what cannot end is written about again and again");
    assert_eq!(r.admission.admit(&bob).await.expect_err("a token that is gone").0, 401);
    again(&mut r).await;

    // Another bob waits for the name, and dave for nothing.
    person(&r.tokens, "bob", "never");
    person(&r.tokens, "dave", "never");
    served(&r).await;
    let dave = r.row("root", "actor", "dave").await;
    assert_eq!((grants(&r, &dave).await.len(), r.row("root", "actor", "bob").await.id), (1, bobs.id));
    let end = |name: &str| json!({"op": "delete", "kind": BADGE, "name": name});
    r.apply("root", json!([end("b1"), end("b2"), end("b3")])).await;
    served(&r).await;
    for gone in [&bobs, &granted, &kept] {
        assert_eq!(stands(&r, gone).await.0, State::Retired, "{}", gone.name);
    }
    let bob = r.row("root", "actor", "bob").await;
    assert!(bob.id != bobs.id && grants(&r, &bob).await.len() == 1);
}

/// `ngd token add` takes any name, that of one of the store's own actors too.
async fn a_name_that_is_taken_holds_up_nobody<S: Store>(r: Rig<S>) {
    person(&r.tokens, "release", "never");
    person(&r.tokens, "dave", "never");
    served(&r).await;
    let dave = r.row("root", "actor", "dave").await;
    assert_eq!(grants(&r, &dave).await.len(), 1);
}

/// The one exception to ADR 0004's rule: `sign-in` ends a sign-in that a person's admit wrote. It
/// makes and changes none, and no other controller ends one.
async fn one_controller_ends_a_sign_in<S: Store>(r: Rig<S>) {
    let row = signs_in(&r, "s1", "ann").await;
    let ann = r.row("root", "actor", "ann").await;
    let as_code = async |controller: &str, target: &Row, change: DecisionRow| {
        let d = about(&r, controller, target, vec![change]).await;
        r.admission.decide(&d).await.map_or_else(|e| e.code, |_| "written")
    };
    let end = |row: &Row| DecisionRow::End { id: row.id, prev: row.rev };
    let fields = |j: Json| j.as_object().expect("fields").clone();
    let change = DecisionRow::Update { id: row.id, prev: row.rev, fields: fields(json!({"ends": "9"})) };
    let make = DecisionRow::Insert { id: Id([7; 16]), kind: "sign_in".into(), name: "s2".into(), about: None, fields: fields(json!({"person": "ann", "code": "c", "made": "0", "ends": "9"})) };
    assert_eq!(as_code("sign-in", &row, change).await, "P0205");
    assert_eq!(as_code("sign-in", &row, make).await, "P0203");
    assert_eq!(as_code("sign-in", &ann, end(&ann)).await, "P0205");
    assert_eq!(as_code("certificates", &row, end(&row)).await, "P0205");
    assert_eq!(as_code("sign-in", &row, end(&row)).await, "written");
    let last = r.reader().await.get(row.id).expect("a read").expect("the row");
    let by = r.row("root", "actor", "controller:sign-in").await;
    assert_eq!((last.state, last.writer), (State::Retired, by.id));
}

/// A store that will not take an enrollment, for as long as it is told so.
#[derive(Default)]
struct Refuses {
    inner: MemStore,
    how: Mutex<Option<Result<Verdict, StoreError>>>,
    asked: AtomicUsize,
}

impl Store for Refuses {
    type Reader = <MemStore as Store>::Reader;

    async fn commit(&self, mut p: Proposal) -> Result<Committed, StoreError> {
        let how = self.how.lock().expect("a lock").clone();
        let enrolls = if let Body::Decision { reason, .. } = &p.body { reason == "enrol" } else { false };
        let Some(how) = how.filter(|_| enrolls) else { return self.inner.commit(p).await };
        self.asked.fetch_add(1, Ordering::Relaxed);
        // A refused entry takes an index and changes nothing, as one from an old state does.
        p.base = Some(Index(0));
        let verdict = how?;
        Ok(Committed { verdict, ..self.inner.commit(p).await? })
    }

    async fn read_latest(&self, b: Budget) -> Result<Self::Reader, StoreError> {
        self.inner.read_latest(b).await
    }

    async fn read_at(&self, at: Index, b: Budget) -> Result<Self::Reader, StoreError> {
        self.inner.read_at(at, b).await
    }

    fn now(&self) -> (i64, i64) {
        self.inner.now()
    }

    fn term(&self) -> Result<u64, StoreError> {
        self.inner.term()
    }
}

/// An enrollment that the store does not take fails no request and no start. It is tried again when
/// the store has moved, by itself when the store did not answer, and not at each request.
#[tokio::test(flavor = "multi_thread")]
async fn an_enrollment_that_is_not_written_fails_nobody() {
    let mut r = rig(Arc::new(Refuses::default()), &folder("people-refuses"), seed_of(&seed_file())).await;
    let say = |how| *r.store.how.lock().expect("a lock") = how;
    let there = async |r: &Rig<Refuses>, name: &str| {
        let rd = r.reader().await;
        let c = Catalog::open(&rd).expect("the catalog");
        let k = c.kind_row(c.root, "actor").expect("a read").expect("the kind");
        c.find(c.root, k.id, name).expect("a read").is_some()
    };
    say(Some(Ok(Verdict::FailedHeld)));
    let bob = person(&r.tokens, "bob", "never");
    for wait in [0, 0, 0, 1100, 0, 0] {
        tokio::time::sleep(Duration::from_millis(wait)).await;
        r.admission.admit(&r.token).await.expect("ann has done nothing");
    }
    assert_eq!(r.store.asked.swap(0, Ordering::Relaxed), 1, "the same entry was sent again to a store that has not moved");
    // Nothing is given by an enrollment that did not happen.
    r.admission.admit(&bob).await.expect("a token of the file");
    let asks = json!({"tenant": "root", "changeset": {"changes": []}}).to_string();
    assert_eq!(r.admission.plan(&bob, asks.as_bytes()).await.0, 403);
    r.apply("root", json!([put("tenant", "a", json!({}))])).await;
    r.admission.admit(&r.token).await.expect("ann");
    assert_eq!(r.store.asked.swap(0, Ordering::Relaxed), 1);
    say(None);
    r.apply("root", json!([put("tenant", "b", json!({}))])).await;
    tokio::time::sleep(Duration::from_millis(1100)).await;
    r.admission.admit(&r.token).await.expect("ann");
    assert!(there(&r, "bob").await);

    say(Some(Err(StoreError::Busy)));
    person(&r.tokens, "dave", "never");
    let auth = Arc::new(Auth::open(&r.tokens).expect("the token file"));
    let opened = Admission::open_with(Arc::clone(&r.store), Arc::clone(&auth), seed_of(&seed_file())).await.expect("a start");
    let look = tokio::spawn(opened.clone().keep_enrolled());
    tokio::time::sleep(Duration::from_millis(1500)).await;
    assert!(!there(&r, "dave").await);
    say(None);
    let since = Instant::now();
    while !there(&r, "dave").await {
        assert!(since.elapsed() < Duration::from_secs(10), "nothing tried it again");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    look.abort();
    r.admission = opened;
}
