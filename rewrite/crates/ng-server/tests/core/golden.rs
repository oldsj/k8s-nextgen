//! What a release does to a store of the release before, on disk and from outside: `ngd` as it
//! ships, started on a copy of `golden/store-0`, and on a store it must refuse. Also the maker of
//! the golden store.

use crate::rig::{Rig, folder, named, put, rig, seed_before, seed_of};
use ng_member::offline::{database_of, digest, open_reader, rebuild};
use ng_member::{Member, MemberConfig};
use ng_storeapi::Reader;
use serde_json::{Value as Json, json};
use std::io::{BufRead, BufReader, Read};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitStatus, Stdio};
use std::sync::Arc;
use std::time::Duration;

const IMAGE: &str = "docker.io/library/busybox:1.37";

/// One of each thing an entry can hold: a tenant's own kind through a migration, a default nobody
/// chose, references that hold, one that waits and one that waited, a deleted object, an approval
/// applied.
async fn fill(r: &Rig<Member>) {
    let actor = "00000000-0000-7000-8000-000000000001";
    r.apply("root", json!([put("tenant", "a", json!({"memory": "1Gi"})), put("node", "n1", json!({"actor": actor}))])).await;
    r.apply("root/a", json!([put("tenant", "b", json!({}))])).await;
    r.apply("root/a", json!([put("volume", "data", json!({"class": "pinned", "size": "1Gi"}))])).await;
    let api = json!({"image": IMAGE, "ports": [{"port": 8080}], "calls": ["db", "later"], "files": [{"path": "/etc/app.conf", "text": "a = 1\n"}]});
    r.apply("root/a", json!([put("workload", "db", json!({"image": IMAGE, "mounts": [{"volume": "data", "path": "/data"}]})), put("workload", "api", api)])).await;
    r.apply("root/a", json!([put("workload", "gone", json!({"image": IMAGE, "calls": ["soon"]}))])).await;
    r.apply("root/a", json!([put("workload", "web", json!({"image": IMAGE, "calls": ["soon"]}))])).await;
    r.apply("root/a", json!([put("workload", "soon", json!({"image": IMAGE}))])).await;
    r.apply("root/a", json!([{"op": "delete", "kind": "workload", "name": "gone"}])).await;
    let note = |field: &str, more: Json| {
        let mut f = json!({"class": "declared", "fields": [{"id": 1, "name": field, "type": {"base": "string", "max_len": 16}, "required": true}]});
        f.as_object_mut().expect("fields").extend(more.as_object().expect("fields").clone());
        put("kind", "note", f)
    };
    r.apply("root/a", json!([note("text", json!({}))])).await;
    r.apply("root/a/b", json!([put("note", "n1", json!({"text": "one"}))])).await;
    r.apply("root/a", json!([note("body", json!({"migration": [{"step": "rename", "field": "text", "to": "body"}]}))])).await;
    r.apply("root/a/b", json!([put("note", "n2", json!({"text": "older"}))])).await;
    let kept = json!({"tenant": "root/a", "changeset": {"changes": [put("workload", "api", json!({"image": IMAGE, "memory": "128Mi"}))]}});
    let (status, answer) = r.admission.approve(&r.token, kept.to_string().as_bytes()).await;
    assert_eq!(status, 200, "{answer}");
    let applied = json!({"tenant": "root/a", "approval": answer["approval"], "request_id": "00000000-0000-4000-8000-000000000002"});
    let (status, answer) = r.admission.apply(&r.token, applied.to_string().as_bytes()).await;
    assert_eq!(status, 200, "{answer}");
}

/// A new store on disk.
pub async fn member(dir: &Path) -> Member {
    assert!(!dir.exists(), "{} is there already", dir.display());
    let member = Member::open(dir, MemberConfig::new(1, "127.0.0.1:1")).await.expect("a new store");
    member.init().await.expect("its only voter");
    while !member.status().ready {
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    member
}

/// A store on disk that a release with this seed made and filled, stopped clean.
async fn make(dir: &Path, seed: &Json) {
    let member = member(dir).await;
    let tokens = folder("make");
    fill(&rig(Arc::new(member.clone()), &tokens, seed_of(seed)).await).await;
    member.stop().await.expect("a clean stop");
    std::fs::remove_dir_all(&tokens).expect("the tokens' folder");
}

/// Makes `golden/store-0` again, in the new folder that STORE names (`golden/README.md`).
#[tokio::test(flavor = "multi_thread")]
#[ignore = "writes a new golden store"]
async fn record() {
    make(&PathBuf::from(std::env::var("STORE").expect("STORE names a new folder")), &seed_before()).await;
}

/// Every file of a folder and its bytes.
fn files(dir: &Path) -> Vec<(PathBuf, Vec<u8>)> {
    let mut out = Vec::new();
    for e in std::fs::read_dir(dir).expect("a folder") {
        let p = e.expect("an entry").path();
        if p.is_dir() { out.extend(files(&p)) } else { out.push((p.clone(), std::fs::read(&p).expect("a file"))) }
    }
    out.sort();
    out
}

/// Starts `ngd` on a store and stops it clean once it listens. Gives how it ended, and what it
/// said as an error.
fn run(work: &Path, store: &Path) -> (ExitStatus, String) {
    let (tokens, key) = (work.join("tokens"), work.join("root-key"));
    std::fs::write(&key, "5a".repeat(32)).expect("a key");
    std::fs::set_permissions(&key, std::fs::Permissions::from_mode(0o600)).expect("its mode");
    let ngd = env!("CARGO_BIN_EXE_ngd");
    let made = Command::new(ngd).args(["token", "add"]).arg(&tokens).args(["ann", "admin", "root", "never"]).output().expect("ngd");
    assert!(made.status.success(), "{made:?}");
    let mut child = Command::new(ngd)
        .arg("--store")
        .arg(store)
        .args(["--listen", "127.0.0.1:0", "--tokens"])
        .arg(&tokens)
        .arg("--root-key")
        .arg(&key)
        .env("TMPDIR", work)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("ngd starts");
    let mut line = String::new();
    BufReader::new(child.stdout.take().expect("its output")).read_line(&mut line).expect("a line or its end");
    if line.contains("listening") {
        assert!(Command::new("kill").arg(child.id().to_string()).status().expect("kill").success());
    }
    let mut said = String::new();
    child.stderr.take().expect("its errors").read_to_string(&mut said).expect("text");
    (child.wait().expect("its end"), said)
}

/// A release that cannot carry the store before it fails here. What it carried is in the log: the
/// database rebuilt from the log alone is the same.
#[test]
fn the_golden_store_is_brought_to_this_release() {
    let work = folder("golden");
    let store = work.join("store");
    for (from, bytes) in files(&golden()) {
        let to = store.join(from.strip_prefix(golden()).expect("in it"));
        std::fs::create_dir_all(to.parent().expect("a folder")).expect("the folder");
        std::fs::write(to, bytes).expect("a copy");
    }
    let (end, said) = run(&work, &store);
    assert!(end.success() && said.contains("kind node_facts is new"), "{end}: {said}");
    let again = work.join("again.db");
    rebuild(&store, &again, None).expect("the log, applied to a new database");
    assert_eq!(digest(&database_of(&store)).expect("a digest"), digest(&again).expect("a digest"));
    assert_eq!(open_reader(&again).expect("a reader").point().cluster_version, ng_sqlstate::RELEASE);
    std::fs::remove_dir_all(&work).expect("the folder");
}

fn golden() -> PathBuf {
    PathBuf::from(concat!(env!("CARGO_MANIFEST_DIR"), "/../../golden/store-0"))
}

/// The judgement comes before the store is opened, so a refusal leaves every byte of the folder,
/// the clean-stop marker with it, for the release before to go on with.
#[tokio::test(flavor = "multi_thread")]
async fn a_refused_release_leaves_the_folder_as_it_was() {
    let work = folder("refused");
    let store = work.join("store");
    let mut other = seed_before();
    named(&mut named(&mut other["kinds"], "node_session")["fields"], "agent")["type"] = json!({"base": "int"});
    make(&store, &other).await;
    let was = files(&store);
    let (end, said) = run(&work, &store);
    assert!(!end.success() && said.contains("P0508"), "{end}: {said}");
    assert!(files(&store) == was, "a refused start wrote in the store's folder: {said}");
    let left: Vec<_> = std::fs::read_dir(&work).expect("a folder").map(|e| e.expect("an entry").file_name()).collect();
    assert_eq!(left.len(), 3, "the copy it judged is gone: {left:?}");
    std::fs::remove_dir_all(&work).expect("the folder");
}
