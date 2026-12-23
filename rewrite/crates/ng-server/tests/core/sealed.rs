//! What stays of a sealed value whose entry was not written, by the store's own answer, and of one
//! whose entry has an unknown fate; the secrets that controllers make for themselves; and what
//! whoever may not read a secret is told of it. The store is the memory store, which is told how the
//! next commits go.

use crate::rig::{Rig, folder, put, rig, seed_file, seed_of};
use crate::{about, fields};
use ng_admission::{Admission, DecisionRow, Make, Own, Refused};
use ng_authz::Catalog;
use ng_control::{Answer, Clocks, Control, Controller, Now, System, View, Watched, id_text};
use ng_crypto::{RootKey, SealKey};
use ng_kinds::display;
use ng_memstore::MemStore;
use ng_model::{Budget, Committed, Id, Index, Page, Proposal, Read, Row, State};
use ng_secrets::Secrets;
use ng_storeapi::{Reader, Store, StoreError};
use serde_json::{Map, Value as Json, json};
use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::time::Duration;

/// How one commit goes.
enum Goes {
    /// Another entry is written after the turn's read and before this one.
    Second,
    /// It is not logged.
    Refused(StoreError),
    /// It is written, and nobody is told.
    Lost,
    /// Nobody is told, and it is written before the next one.
    Late,
    /// It is written with this name, which no route takes, by somebody or by whoever asked.
    AsOwn(&'static str, Option<Id>),
}

#[derive(Default)]
struct Told {
    inner: MemStore,
    next: Mutex<VecDeque<Goes>>,
    late: Mutex<Option<Proposal>>,
}

impl Store for Told {
    type Reader = <MemStore as Store>::Reader;

    async fn commit(&self, mut p: Proposal) -> Result<Committed, StoreError> {
        let late = self.late.lock().expect("a lock").take();
        if let Some(late) = late {
            self.inner.commit(late).await?;
        }
        let goes = self.next.lock().expect("a lock").pop_front();
        match goes {
            None => {}
            Some(Goes::Second) => {
                let other = Proposal { base: None, request: None, rows: Vec::new(), refs: Vec::new(), ..p.clone() };
                self.inner.commit(other).await?;
            }
            Some(Goes::Refused(e)) => return Err(e),
            Some(Goes::Lost) => {
                self.inner.commit(p).await?;
                return Err(StoreError::Unknown);
            }
            Some(Goes::Late) => {
                *self.late.lock().expect("a lock") = Some(p);
                return Err(StoreError::Unknown);
            }
            Some(Goes::AsOwn(name, by)) => {
                for row in &mut p.rows {
                    (row.name, row.writer) = (name.into(), by.unwrap_or(row.writer));
                }
            }
        }
        self.inner.commit(p).await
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

struct Values {
    rig: Rig<Watched<Told>>,
    told: Arc<Told>,
    dir: PathBuf,
    secrets: Secrets,
    root: Id,
}

async fn values(name: &str) -> Values {
    let at = folder(name);
    let told = Arc::new(Told::default());
    let rig = rig(Arc::new(Watched::new(Arc::clone(&told))), &at, seed_of(&seed_file())).await;
    let dir = at.join("values");
    let secrets = opened(&dir);
    rig.admission.keep_values(secrets.vault()).await.expect("the values");
    let root = rig.row("root", "tenant", "root").await.id;
    Values { rig, told, dir, secrets, root }
}

fn opened(dir: &Path) -> Secrets {
    let key = SealKey::new(&RootKey::parse(&"5a".repeat(32)).expect("a root key")).expect("a key");
    Secrets::open(Some(dir), key).expect("the folder of values")
}

impl Values {
    /// Sets a secret's field, with the commits going so, and gives the status and the answer.
    async fn set(&self, name: &str, request: u8, value: &str, goes: impl IntoIterator<Item = Goes>) -> (u16, Json) {
        self.told.next.lock().expect("a lock").extend(goes);
        let request = format!("00000000-0000-7000-8000-0000000000{request:02x}");
        let body = json!({"tenant": "root", "name": name, "request_id": request, "set": {"password": value}}).to_string();
        self.secrets.change(&self.rig.admission, &self.rig.token, body.as_bytes(), false).await
    }

    /// The start after a kill, on the same store and the same folder.
    async fn again(mut self) -> Values {
        self.rig.admission = Admission::open_with(Arc::clone(&self.rig.store), Arc::clone(&self.rig.auth), seed_of(&seed_file())).await.expect("admission");
        self.secrets = opened(&self.dir);
        self.rig.admission.keep_values(self.secrets.vault()).await.expect("the values");
        self
    }

    /// The live objects of a kind in the root, each with its fields.
    async fn all(&self, kind: &str) -> Vec<(Row, Map<String, Json>)> {
        let r = self.rig.reader().await;
        let c = Catalog::open(&r).expect("the catalog");
        let def = c.def(&c.kind_row(c.root, kind).expect("a read").expect("the kind")).expect("a kind");
        let kind = c.kind_row(c.root, kind).expect("a read").expect("the kind").id;
        let rows = r.list(c.root, kind, Page { after: None, limit: 100 }).expect("a list").items.into_iter().filter(|r| r.state == State::Live);
        rows.map(|row| {
            let of = def.fields.iter().map(|f| (f.name.clone(), display(&f.ty, &def.read(f, row.fields.get(&f.id))))).collect();
            (row, of)
        })
        .collect()
    }

    /// The versions the folder has of each secret, by its identity: whether each has a value. What
    /// those take that the store names is what the tenant is charged, once each secret was looked at.
    async fn there(&self) -> BTreeMap<String, BTreeMap<u64, bool>> {
        let mut named = BTreeSet::new();
        for (secret, fields) in self.all("secret").await {
            let versions: Vec<u64> = fields["versions"].as_array().expect("versions").iter().filter_map(|v| v["n"].as_u64()).collect();
            let step = json!({"tenant": id_text(self.root), "versions": versions});
            for provider in ng_secrets::systems(&self.secrets) {
                provider.take(secret.id, step.clone()).await;
            }
            named.extend(versions.into_iter().map(|n| (hex(secret.id), n)));
        }
        let (mut out, mut bytes) = (BTreeMap::<String, BTreeMap<u64, bool>>::new(), 0);
        for f in std::fs::read_dir(&self.dir).expect("the folder") {
            let f = f.expect("a file");
            let name = f.file_name().into_string().expect("a name");
            if let [_, secret, version] = name.split('.').collect::<Vec<_>>()[..] {
                let (version, long) = (version.parse().expect("a number"), f.metadata().expect("a file").len());
                bytes += if named.contains(&(secret.to_owned(), version)) { long } else { 0 };
                out.entry(secret.into()).or_default().insert(version, long > 0);
            }
        }
        assert_eq!(self.secrets.vault().bytes(self.root), bytes, "what the tenant is charged");
        out
    }

    /// The versions of a secret that have a value, and those whose number alone is kept.
    async fn of(&self, name: &str) -> (Vec<u64>, Vec<u64>) {
        let id = self.rig.row("root", "secret", name).await.id;
        let all = self.there().await.remove(&hex(id)).unwrap_or_default();
        let (with, without): (Vec<_>, Vec<_>) = all.into_iter().partition(|(_, value)| *value);
        (with.into_iter().map(|(n, _)| n).collect(), without.into_iter().map(|(n, _)| n).collect())
    }

    /// Has the controller of certificates make a version of a key of its own, in the entry that writes
    /// the certificate which names it, with the commits going so.
    async fn certificate(&self, key: &str, names: &str, goes: impl IntoIterator<Item = Goes>) -> Result<Index, Refused> {
        let domain = self.rig.row("root", "domain", "own").await;
        let version = json!({"own": names});
        let row = match self.all("certificate").await.pop() {
            Some((c, _)) => DecisionRow::Update { id: c.id, prev: c.rev, fields: fields(json!({"key_version": version})) },
            None => DecisionRow::Insert { id: Id([5; 16]), kind: "certificate".into(), name: "own".into(), about: None, fields: fields(json!({"domain": "own", "key_secret": key, "key_version": version})) },
        };
        let mut d = about(&self.rig, "certificates", &domain, vec![row]).await;
        d.own = vec![Own { name: key.into(), field: "key".into(), make: Make::SigningKey }];
        self.told.next.lock().expect("a lock").extend(goes);
        self.rig.admission.decide(&d).await
    }
}

fn hex(id: Id) -> String {
    id.0.iter().map(|b| format!("{b:02x}")).collect()
}

const ONE: &str = "b25l";
const TWO: &str = "dHdv";

#[tokio::test(flavor = "multi_thread")]
async fn a_value_whose_entry_was_not_written_goes() {
    let v = values("not-written").await;
    let refused = |(status, answer): (u16, Json), code: &str| assert!(status == 409 && answer.to_string().contains(code), "{status} {answer}");
    let made = |(status, answer): (u16, Json), n: u64| assert!(status == 200 && answer["version"] == n, "version {n}: {status} {answer}");

    // The store says that it was not written: nothing of a new secret stays.
    let too_large = || [Goes::Refused(StoreError::TooLarge)];
    refused(v.set("db", 1, ONE, too_large()).await, "P0603");
    assert_eq!(v.set("db", 1, ONE, [Goes::Refused(StoreError::NotLeader { leader: None })]).await.0, 503);
    assert!(v.there().await.is_empty());
    let (status, answer) = v.set("db", 1, ONE, [Goes::Second, Goes::Second, Goes::Second, Goes::Second, Goes::Second]).await;
    assert!(status == 503 && v.there().await.is_empty(), "{status} {answer}");
    made(v.set("db", 1, ONE, [Goes::Second]).await, 1);
    assert_eq!((v.of("db").await, v.there().await.len()), ((vec![1], vec![]), 1));

    // Nor of a version. The same values take the number again, and other values do not.
    made(v.set("db", 2, TWO, [Goes::Second, Goes::Second]).await, 2);
    assert_eq!(v.of("db").await, (vec![1, 2], vec![]));
    refused(v.set("db", 3, ONE, too_large()).await, "P0603");
    assert_eq!(v.of("db").await, (vec![1, 2], vec![3]));
    made(v.set("db", 4, TWO, []).await, 4);
    assert_eq!(v.of("db").await, (vec![1, 2, 4], vec![]));

    // The store does not say: the value stays, and the same request finds its entry.
    assert_eq!(v.set("db", 5, ONE, [Goes::Lost]).await.0, 500);
    made(v.set("db", 5, ONE, []).await, 5);
    assert_eq!(v.of("db").await, (vec![1, 2, 4, 5], vec![]));
    // It lands once the same request has been judged again: the second is the one not written.
    assert_eq!(v.set("db", 6, TWO, [Goes::Late]).await.0, 500);
    made(v.set("db", 6, TWO, []).await, 6);
    assert_eq!(v.of("db").await, (vec![1, 2, 4, 5, 6], vec![7]));
    assert_eq!(v.set("new", 7, ONE, [Goes::Late]).await.0, 500);
    made(v.set("new", 7, ONE, []).await, 1);
    assert_eq!((v.of("new").await, v.there().await.len()), ((vec![1], vec![]), 2));
    // Or once another request has been judged under its ID.
    assert_eq!(v.set("db", 8, ONE, [Goes::Late]).await.0, 500);
    refused(v.set("db", 8, TWO, []).await, "P0701");
    assert_eq!(v.of("db").await, (vec![1, 2, 4, 5, 6, 8], vec![9]));
    made(v.set("db", 9, ONE, []).await, 10);
}

/// The key of a certificate and the row that names it are one entry. After a stop at any point both
/// are there or neither is, and what no entry names is charged to nobody.
#[tokio::test(flavor = "multi_thread")]
async fn a_controllers_own_key_and_its_row_are_written_together() {
    const KEY: &str = "tls-own";
    let v = values("own").await;
    v.rig.apply("root", json!([put("domain", "own", json!({"domain": "example.test"}))])).await;
    let charged = |v: &Values| v.secrets.vault().bytes(v.root);
    let neither = async |v: &Values| v.all("certificate").await.is_empty() && v.all("secret").await.is_empty();
    let second = || (0..5).map(|_| Goes::Second).collect::<Vec<_>>();
    for goes in [vec![Goes::Refused(StoreError::TooLarge)], vec![Goes::Refused(StoreError::NotLeader { leader: None })], second()] {
        assert_eq!(v.certificate(KEY, KEY, goes).await.expect_err("it is not written").code, "S0503");
        assert!(neither(&v).await && v.there().await.is_empty());
    }
    // It stops between the two: the key is there, and nothing names it or ever will.
    v.certificate(KEY, KEY, [Goes::Refused(StoreError::Unknown)]).await.expect_err("nobody knows");
    assert_eq!((neither(&v).await, v.there().await.len(), charged(&v)), (true, 1, 0));
    let v = v.again().await;
    assert_eq!((neither(&v).await, v.there().await.len(), charged(&v)), (true, 1, 0));

    // It stops after the entry, and before anybody is told.
    v.certificate(KEY, KEY, [Goes::Lost]).await.expect_err("nobody knows");
    let v = v.again().await;
    let names = async |v: &Values, n: u64| {
        let (certificate, secret) = (v.all("certificate").await.pop().expect("the certificate"), v.all("secret").await.pop().expect("its key"));
        assert_eq!((&certificate.1["key_secret"], &certificate.1["key_version"], &secret.1["version"]), (&json!(KEY), &json!(n), &json!(n)));
        let last = secret.1["versions"].as_array().expect("versions").last().expect("a version").clone();
        assert_eq!((&last["n"], &last["by"], &last["how"], &last["fields"]), (&json!(n), &json!("controller:certificates"), &json!("generated"), &json!("key")));
        assert_eq!((secret.0.name.as_str(), secret.0.writer), (KEY, certificate.0.writer));
        secret.0.id
    };
    let secret = names(&v, 1).await;
    assert_eq!((v.of(KEY).await, v.there().await.len(), charged(&v) > 0), ((vec![1], vec![]), 2, true));
    // The store moved under it once: the key made first is gone, and its number is given to no other.
    v.certificate(KEY, KEY, [Goes::Second]).await.expect("a new key");
    assert_eq!((names(&v, 3).await, v.of(KEY).await), (secret, (vec![1, 3], vec![])));
    let keys = [1, 3].map(|n| v.secrets.delivered(secret, n).expect("a value").into_iter().find(|f| f.name == "key").expect("the key").value.expose().to_vec());
    assert!(keys[0] != keys[1] && keys.iter().all(|k| k.len() > 100), "{:?}", keys.map(|k| k.len()));

    // A name is made only by the controller it is kept for, and what a row names is made here.
    let was = (v.rig.digest().await, v.there().await);
    for (key, names, code) in [("sign-in-key", "sign-in-key", "P0507"), ("db", "db", "P0507"), (KEY, "tls-other", "P0203")] {
        assert_eq!(v.certificate(key, names, []).await.expect_err("it is refused").code, code, "{key} {names}");
    }
    assert!(was == (v.rig.digest().await, v.there().await));
    // What somebody else wrote under such a name is not taken for the controller's.
    assert_eq!(v.set("mine", 1, ONE, [Goes::AsOwn("tls-theirs", None)]).await.0, 200);
    let was = (v.rig.digest().await, v.there().await);
    let refused = v.certificate("tls-theirs", "tls-theirs", []).await.expect_err("it is another's");
    assert!(refused.code == "D0103" && refused.message.contains("was written by ann"), "{refused:?}");
    assert!(was == (v.rig.digest().await, v.there().await));
}

/// A controller of certificates as the platform's will be: a decision makes the key and the row, a
/// step with the authority gives the chain, and a decision writes it.
struct Certificates;

impl Controller for Certificates {
    fn name(&self) -> &'static str {
        "certificates"
    }

    fn decide(&self, v: &View<'_>, _: Now) -> Answer {
        let d = v.object();
        let key = format!("tls-{}", d.name);
        let write = |own, row| Answer::Write(ng_control::Decision { reason: "a test".into(), reads: vec![Read { id: d.id, rev: d.rev }], rows: vec![row], own });
        let Some(c) = v.its("certificate").next() else {
            let own = vec![Own { name: key.clone(), field: "key".into(), make: Make::SigningKey }];
            return write(own, DecisionRow::Insert { id: v.fresh(0), kind: "certificate".into(), name: d.name.clone(), about: None, fields: fields(json!({"domain": d.name, "key_secret": key, "key_version": {"own": key}})) });
        };
        if !c.text("chain").is_empty() {
            return Answer::Nothing { why: "it has its chain".into() };
        }
        match v.took("acme").and_then(|t| t.said["chain"].as_str()) {
            Some(chain) => write(Vec::new(), DecisionRow::Update { id: c.id, prev: c.rev, fields: fields(json!({"chain": chain})) }),
            None => Answer::Step { system: "acme", step: json!({"key": c.int("key_version")}), why: "it has no chain".into() },
        }
    }
}

/// An authority that takes a while, and reads the key where it is kept.
struct Acme {
    secrets: Secrets,
    key: Id,
    asked: Mutex<Vec<Json>>,
}

impl System for Acme {
    fn name(&self) -> &'static str {
        "acme"
    }

    fn take(&self, _: Id, step: Json) -> Pin<Box<dyn Future<Output = Json> + Send + '_>> {
        self.asked.lock().expect("a lock").push(step.clone());
        Box::pin(async move {
            tokio::time::sleep(Duration::from_millis(300)).await;
            let fields = self.secrets.delivered(self.key, step["key"].as_u64().expect("a version")).expect("the key");
            json!({"chain": format!("for a key of {} bytes", fields.iter().find(|f| f.name == "key").expect("the key").value.expose().len())})
        })
    }
}

/// A controller that acts on gateways and has a key of its own.
struct SignIn(Arc<Mutex<Vec<Saw>>>);

/// An object it was asked about, and the secrets in the view.
type Saw = (String, Vec<String>);

impl Controller for SignIn {
    fn name(&self) -> &'static str {
        "sign-in"
    }

    fn decide(&self, v: &View<'_>, _: Now) -> Answer {
        let own = v.all("secret").iter().map(|s| s.name.clone()).collect();
        self.0.lock().expect("a lock").push((v.object().name.clone(), own));
        Answer::Nothing { why: "a test".into() }
    }
}

/// ngd is killed while a step runs. The step is taken again, with the key that the store names, and
/// one certificate comes of it.
#[tokio::test(flavor = "multi_thread")]
async fn a_certificate_has_one_key_whenever_it_stops() {
    let v = values("flow").await;
    v.rig.apply("root", json!([put("domain", "own", json!({"domain": "example.test"}))])).await;
    let mut asked = Vec::new();
    // The key's identity is known once the first decision is written.
    for start in 0..3 {
        let key = v.all("secret").await.pop().map_or(Id([0; 16]), |(row, _)| row.id);
        let acme = Arc::new(Acme { secrets: v.secrets.clone(), key, asked: Mutex::default() });
        let control = Control::new(Arc::clone(&v.rig.store), v.rig.admission.clone(), vec![Box::new(Certificates)], vec![acme.clone()], Clocks::default()).await.expect("the runtime");
        let running = tokio::spawn(control.run());
        tokio::time::sleep(Duration::from_millis(if start < 2 { 200 } else { 1500 })).await;
        running.abort();
        asked.append(&mut acme.asked.lock().expect("a lock"));
    }
    assert_eq!(asked, [json!({"key": 1}), json!({"key": 1}), json!({"key": 1})]);
    let [(certificate, fields)] = &v.all("certificate").await[..] else { panic!("there is one certificate") };
    assert!(fields["chain"].as_str().is_some_and(|c| c.starts_with("for a key of 1")), "{fields:?}");
    assert_eq!((certificate.rev, v.of("tls-own").await), (2, (vec![1], vec![])));
}

/// A secret under a name that is kept for a controller concerns every object the controller acts on,
/// and its view holds those alone.
#[tokio::test(flavor = "multi_thread")]
async fn a_controllers_own_secret_leads_to_all_it_acts_on() {
    let v = values("own-path").await;
    let gateway = |name: &str| put("gateway", name, json!({"node": "one", "address": "192.0.2.7"}));
    v.rig.apply("root", json!([put("node", "one", json!({"actor": "one"})), gateway("a"), gateway("b")])).await;
    let saw = Arc::new(Mutex::new(Vec::new()));
    let issuer = Arc::new(Issuer);
    let control = Control::new(Arc::clone(&v.rig.store), v.rig.admission.clone(), vec![Box::new(SignIn(Arc::clone(&saw)))], vec![issuer], Clocks::default()).await.expect("the runtime");
    tokio::spawn(control.run());
    let seen = async || {
        tokio::time::sleep(Duration::from_millis(500)).await;
        let mut all = std::mem::take(&mut *saw.lock().expect("a lock"));
        all.sort();
        all
    };
    let both = |own: &[&str]| ["a", "b"].map(|name| (name.to_owned(), own.iter().map(|s| (*s).to_owned()).collect::<Vec<_>>())).to_vec();
    assert_eq!(seen().await, both(&[]));
    assert_eq!(v.set("db", 1, ONE, []).await.0, 200);
    assert_eq!(seen().await, [], "a secret of a person's");
    assert_eq!(v.set("mine", 2, ONE, [Goes::AsOwn("sign-in-key", None)]).await.0, 200);
    assert_eq!(seen().await, both(&["sign-in-key"]));
    v.rig.apply("root", json!([{"op": "delete", "kind": "secret", "name": "sign-in-key"}])).await;
    assert_eq!(seen().await, both(&[]));
}

struct Issuer;

impl System for Issuer {
    fn name(&self) -> &'static str {
        "issuer"
    }

    fn take(&self, _: Id, _: Json) -> Pin<Box<dyn Future<Output = Json> + Send + '_>> {
        Box::pin(async { Json::Null })
    }
}

/// Contract case 174 has the same of a secret that another person wrote.
#[tokio::test(flavor = "multi_thread")]
async fn who_may_not_read_a_secret_is_told_only_that() {
    let v = values("told").await;
    // No route makes one of the control plane's own.
    assert_eq!(v.set("mine", 1, ONE, [Goes::AsOwn("sign-in-key", Some(Id([9; 16])))]).await.0, 200);
    assert_eq!(v.of("sign-in-key").await.0, [1]);
    let web = |reads: Json| put("workload", "web", json!({"image": "docker.io/library/busybox:1.37", "secrets": [reads]}));
    for asks in [
        web(json!({"secret": "sign-in-key", "field": "nothing", "path": "/run/secrets/x"})),
        web(json!({"secret": "sign-in-key", "field": "password", "version": 7, "path": "/run/secrets/x"})),
        web(json!({"secret": "sign-in-key", "path": "/run/secrets/x"})),
        put("domain", "own", json!({"domain": "example.test", "credential": "sign-in-key"})),
    ] {
        let (codes, said) = v.rig.refused(&v.rig.token, "root", json!([asks])).await;
        assert!(codes == ["P0507"] && !said.contains("password"), "{asks}: {codes:?} {said}");
    }
}
