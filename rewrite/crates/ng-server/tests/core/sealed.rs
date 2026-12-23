//! What stays of a sealed value whose entry was not written, by the store's own answer, and of one
//! whose entry has an unknown fate; and what whoever may not read a secret is told of it. The store
//! is the memory store, which is told how the next commits go.

use crate::rig::{Rig, folder, put, rig, seed_file, seed_of};
use ng_crypto::{RootKey, SealKey};
use ng_memstore::MemStore;
use ng_model::{Budget, Committed, Id, Index, Proposal};
use ng_secrets::Secrets;
use ng_storeapi::{Store, StoreError};
use serde_json::{Value as Json, json};
use std::collections::{BTreeMap, VecDeque};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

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
    /// It is written as the control plane's own controller would write it.
    AsOwn(&'static str),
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
            Some(Goes::AsOwn(name)) => {
                for row in &mut p.rows {
                    (row.name, row.writer) = (name.into(), Id([9; 16]));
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
    rig: Rig<Told>,
    dir: PathBuf,
    secrets: Secrets,
    root: Id,
}

async fn values(name: &str) -> Values {
    let at = folder(name);
    let rig = rig(Arc::new(Told::default()), &at, seed_of(&seed_file())).await;
    let dir = at.join("values");
    let key = SealKey::new(&RootKey::parse(&"5a".repeat(32)).expect("a root key")).expect("a key");
    let secrets = Secrets::open(Some(&dir), key).expect("the folder of values");
    rig.admission.keep_values(secrets.vault()).await.expect("the values");
    let root = rig.row("root", "tenant", "root").await.id;
    Values { rig, dir, secrets, root }
}

impl Values {
    /// Sets a secret's field, with the commits going so, and gives the status and the answer.
    async fn set(&self, name: &str, request: u8, value: &str, goes: impl IntoIterator<Item = Goes>) -> (u16, Json) {
        self.rig.store.next.lock().expect("a lock").extend(goes);
        let request = format!("00000000-0000-7000-8000-0000000000{request:02x}");
        let body = json!({"tenant": "root", "name": name, "request_id": request, "set": {"password": value}}).to_string();
        self.secrets.change(&self.rig.admission, &self.rig.token, body.as_bytes(), false).await
    }

    /// The versions the folder has of each secret, by its identity: whether each has a value. What
    /// they take is what the tenant is charged.
    fn there(&self) -> BTreeMap<String, BTreeMap<u64, bool>> {
        let (mut out, mut bytes) = (BTreeMap::<String, BTreeMap<u64, bool>>::new(), 0);
        for f in std::fs::read_dir(&self.dir).expect("the folder") {
            let f = f.expect("a file");
            let name = f.file_name().into_string().expect("a name");
            if let [_, secret, version] = name.split('.').collect::<Vec<_>>()[..] {
                let long = f.metadata().expect("a file").len();
                bytes += long;
                out.entry(secret.into()).or_default().insert(version.parse().expect("a number"), long > 0);
            }
        }
        assert_eq!(self.secrets.vault().bytes(self.root), bytes, "what the tenant is charged");
        out
    }

    /// The versions of a secret that have a value, and those whose number alone is kept.
    async fn of(&self, name: &str) -> (Vec<u64>, Vec<u64>) {
        let id = self.rig.row("root", "secret", name).await.id;
        let id: String = id.0.iter().map(|b| format!("{b:02x}")).collect();
        let all = self.there().remove(&id).unwrap_or_default();
        let (with, without): (Vec<_>, Vec<_>) = all.into_iter().partition(|(_, value)| *value);
        (with.into_iter().map(|(n, _)| n).collect(), without.into_iter().map(|(n, _)| n).collect())
    }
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
    assert!(v.there().is_empty(), "{:?}", v.there());
    let (status, answer) = v.set("db", 1, ONE, [Goes::Second, Goes::Second, Goes::Second, Goes::Second, Goes::Second]).await;
    assert!(status == 503 && v.there().is_empty(), "{status} {answer} {:?}", v.there());
    made(v.set("db", 1, ONE, [Goes::Second]).await, 1);
    assert_eq!((v.of("db").await, v.there().len()), ((vec![1], vec![]), 1));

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
    assert_eq!((v.of("new").await, v.there().len()), ((vec![1], vec![]), 2));
    // Or once another request has been judged under its ID.
    assert_eq!(v.set("db", 8, ONE, [Goes::Late]).await.0, 500);
    refused(v.set("db", 8, TWO, []).await, "P0701");
    assert_eq!(v.of("db").await, (vec![1, 2, 4, 5, 6, 8], vec![9]));
    made(v.set("db", 9, ONE, []).await, 10);
}

/// Contract case 174 has the same of a secret that another person wrote.
#[tokio::test(flavor = "multi_thread")]
async fn who_may_not_read_a_secret_is_told_only_that() {
    let v = values("told").await;
    // No route makes one of the control plane's own.
    assert_eq!(v.set("mine", 1, ONE, [Goes::AsOwn("sign-in-key")]).await.0, 200);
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
