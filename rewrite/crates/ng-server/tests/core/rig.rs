//! What the core tests share: a store with an admin's token, and the seed of a release before
//! this one.

use ng_admission::Admission;
use ng_authz::{Auth, Catalog, add_token};
use ng_kinds::{Seed, parse_seed};
use ng_model::{Budget, Caller, Hash, Row};
use ng_storeapi::{Reader, Store};
use serde_json::{Value as Json, json};
use std::path::{Path, PathBuf};
use std::sync::Arc;

pub const SEED: &str = include_str!("../../../../seed/kinds.json");

/// A folder of a test's own, not there yet.
pub fn folder(name: &str) -> PathBuf {
    let d = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join(format!("core-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    d
}

pub fn put(kind: &str, name: &str, fields: Json) -> Json {
    json!({"op": "put", "kind": kind, "name": name, "fields": fields})
}

/// This release's seed as its file has it.
pub fn seed_file() -> Json {
    serde_json::from_str(SEED).expect("the seed is JSON")
}

/// The one of a list that has this name.
pub fn named<'a>(list: &'a mut Json, name: &str) -> &'a mut Json {
    list.as_array_mut().expect("a list").iter_mut().find(|x| x["name"] == name).unwrap_or_else(|| panic!("there is no {name}"))
}

/// The seed of a release before this one: without the kind `node_facts`, the field
/// `memory_overcommit` of a node, a workload's `root_size`, `scratch` and `ports[].ipv4` with their
/// copies in a placement, a placement's `limit` and `charge`, a volume's `from_backup`,
/// `from_node` and `from_copy`, the fact `sandbox` of two diagnoses and `restore` of one, the diagnosis
/// R0120 and the controller `records`, with another default for a workload's memory, another budget for `instances`
/// and one kind less that `sessions` writes. No release shipped it: it stands for the first that will.
pub fn seed_before() -> Json {
    let mut j = seed_file();
    j["cluster_version"] = json!(0);
    j["kinds"].as_array_mut().expect("kinds").retain(|k| k["name"] != "node_facts");
    named(&mut j["kinds"], "node")["fields"].as_array_mut().expect("fields").retain(|f| f["name"] != "memory_overcommit");
    let workload = named(&mut j["kinds"], "workload");
    named(&mut workload["fields"], "memory")["default"] = json!("64Mi");
    workload["diagnoses"].as_array_mut().expect("diagnoses").retain(|d| d["code"] != "R0120");
    for d in workload["diagnoses"].as_array_mut().expect("diagnoses") {
        d["facts"].as_array_mut().expect("facts").retain(|f| f["name"] != "sandbox" && f["name"] != "restore");
    }
    let new = |name: &Json| ["root_size", "scratch", "limit", "charge", "from_backup", "from_node", "from_copy"].iter().any(|n| name == n);
    for kind in ["workload", "placement"] {
        let fields = &mut named(&mut j["kinds"], kind)["fields"];
        fields.as_array_mut().expect("fields").retain(|f| !new(&f["name"]));
        named(fields, "ports")["type"]["elem"]["fields"].as_array_mut().expect("fields").retain(|f| f["name"] != "ipv4");
    }
    named(&mut j["kinds"], "volume")["fields"].as_array_mut().expect("fields").retain(|f| !new(&f["name"]));
    let copies = named(&mut j["kinds"], "placement")["copies"].as_array_mut().expect("copies");
    copies.retain(|c| *c != "workload.root_size" && *c != "workload.scratch");
    named(&mut j["controllers"], "diagnoses")["diagnoses"].as_array_mut().expect("diagnoses").retain(|d| d != "R0120");
    j["controllers"].as_array_mut().expect("controllers").retain(|c| c["name"] != "records");
    named(&mut j["controllers"], "sessions")["writes"] = json!(["node_session"]);
    let instances = named(&mut j["controllers"], "instances");
    instances["budget"] = json!(10);
    for c in j["controllers"].as_array_mut().expect("controllers") {
        if let Some(reads) = c.get_mut("reads").and_then(Json::as_array_mut) {
            reads.retain(|r| r["kind"] != "node_facts" && !(r["kind"] == "node" && r["field"] == "memory_overcommit") && !new(&r["field"]));
        }
    }
    j
}

pub fn seed_of(j: &Json) -> Seed {
    parse_seed(&j.to_string()).unwrap_or_else(|e| panic!("{e}"))
}

/// A store with admission open on it, and the token of an admin of the root.
pub struct Rig<S> {
    pub store: Arc<S>,
    pub auth: Arc<Auth>,
    pub token: String,
    pub tokens: PathBuf,
    pub admission: Admission,
}

pub async fn rig<S: Store>(store: Arc<S>, dir: &Path, seed: Seed) -> Rig<S> {
    std::fs::create_dir_all(dir).expect("a folder for the tokens");
    let file = dir.join("tokens");
    let token = add_token(&file, "ann", "admin", "root", "never", None).expect("a token");
    let auth = Arc::new(Auth::open(&file).expect("the token file"));
    let admission = Admission::open_with(Arc::clone(&store), Arc::clone(&auth), seed).await.expect("admission");
    Rig { store, auth, token, tokens: file, admission }
}

impl<S: Store> Rig<S> {
    /// Applies changes as the admin, and gives the answer.
    pub async fn apply(&self, tenant: &str, changes: Json) -> Json {
        let body = json!({"tenant": tenant, "changeset": {"changes": changes}}).to_string();
        let (status, answer) = self.admission.apply(&self.token, body.as_bytes()).await;
        assert_eq!(status, 200, "{body}: {answer}");
        answer
    }

    /// The codes a changeset is refused with, and its error in words.
    pub async fn refused(&self, token: &str, tenant: &str, changes: Json) -> (Vec<String>, String) {
        let body = json!({"tenant": tenant, "changeset": {"changes": changes}}).to_string();
        let (status, answer) = self.admission.apply(token, body.as_bytes()).await;
        assert_eq!(status, 409, "{answer}");
        let codes = answer["rejections"].as_array().expect("rejections").iter();
        (codes.map(|r| r["code"].as_str().expect("a code").into()).collect(), answer["error"].to_string())
    }

    pub async fn reader(&self) -> S::Reader {
        self.store.read_latest(Budget { caller: Caller::System, millis: 10_000 }).await.expect("a reader")
    }

    /// The live object of a kind and name in a tenant.
    pub async fn row(&self, tenant: &str, kind: &str, name: &str) -> Row {
        let r = self.reader().await;
        let c = Catalog::open(&r).expect("the catalog");
        let t = c.tenant_id(tenant).expect("a read").expect("the tenant");
        let k = c.kind_row(t, kind).expect("a read").expect("the kind");
        c.find(t, k.id, name).expect("a read").unwrap_or_else(|| panic!("there is no {kind} {name} in {tenant}"))
    }

    pub async fn digest(&self) -> Hash {
        self.reader().await.digest().expect("a digest")
    }
}
