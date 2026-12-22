//! Makes the golden store: a small store of the release before this one, on disk, stopped clean.
//!
//! Usage: make-store DIR   (DIR must not exist)

use core_tests::{Rig, rig, seed_before, seed_of};
use ng_member::{Member, MemberConfig};
use serde_json::{Value as Json, json};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

fn put(kind: &str, name: &str, fields: Json) -> Json {
    json!({"op": "put", "kind": kind, "name": name, "fields": fields})
}

const IMAGE: &str = "docker.io/library/busybox:1.37";

/// One of each thing an entry can hold: a tenant's own kind through a migration, a default nobody
/// chose, references that hold and one that waits, a deleted object, an approval applied, a secret.
async fn fill(r: &Rig<Member>) {
    let actor = "00000000-0000-7000-8000-000000000001";
    r.apply("root", json!([put("tenant", "a", json!({"memory": "1Gi"})), put("node", "n1", json!({"actor": actor}))])).await;
    r.apply("root/a", json!([put("tenant", "b", json!({}))])).await;
    r.apply("root/a", json!([put("volume", "data", json!({"class": "pinned", "size": "1Gi"}))])).await;
    let api = json!({"image": IMAGE, "ports": [{"port": 8080}], "calls": ["db", "later"], "files": [{"path": "/etc/app.conf", "text": "a = 1\n"}]});
    r.apply("root/a", json!([put("workload", "db", json!({"image": IMAGE, "mounts": [{"volume": "data", "path": "/data"}]})), put("workload", "api", api)])).await;
    r.apply("root/a", json!([put("workload", "gone", json!({"image": IMAGE}))])).await;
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

#[tokio::main]
async fn main() {
    let dir = PathBuf::from(std::env::args().nth(1).expect("usage: make-store DIR"));
    assert!(!dir.exists(), "{} is there already", dir.display());
    std::fs::create_dir_all(&dir).expect("the folder");
    let member = Member::open(&dir, MemberConfig::new(1, "127.0.0.1:1")).await.expect("a new store");
    member.init().await.expect("its only voter");
    while !member.status().ready {
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    let tokens = std::env::temp_dir().join(format!("ng-make-store-{}", std::process::id()));
    let r = rig(Arc::new(member.clone()), &tokens, seed_of(&seed_before())).await;
    fill(&r).await;
    println!("{}", member.stop().await.expect("a clean stop"));
    std::fs::remove_dir_all(&tokens).expect("the tokens' folder");
}
