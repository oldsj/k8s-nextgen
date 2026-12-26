//! Sealed values and their versions: set, generate, import, roll, destroy. A value leaves this
//! crate only inside a node's session.
//!
//! What a change of a secret comes to is judged by admission, in one turn with its entry
//! (`ng_admission`'s `secrets.rs`): it is told the names of the fields and how long the values are.
//! The values stay here, and are sealed in the turn when it has judged them ([`folder`]).
#![forbid(unsafe_code)]

mod folder;
mod watch;

use folder::Folder;
pub use folder::check;
pub use watch::{controllers, systems};
use ng_admission::{Admission, Field, Made, Sealer, Sealing, SecretAsk, Vault};
use ng_apitypes::{SecretChange, SecretValue};
use ng_crypto::{Repository, SealKey};
use ng_model::Id;
use serde_json::{Value as Json, json};
use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;
use std::sync::Arc;

/// How long a generated value is, of 62 characters: 190 bits.
const GENERATED: usize = 32;

/// The sealed values of the cluster's secrets. Cheap to clone.
#[derive(Clone)]
pub struct Secrets(Arc<Folder>);

/// One field of a version, for a node's session.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SecretField {
    pub name: String,
    pub value: SecretValue,
}

/// Why a version cannot be delivered.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum NoValue {
    /// No value is held for it (R0501).
    Missing,
    /// What is held could not be read or opened.
    Failed(String),
}

impl Secrets {
    /// The values sealed under this folder, or, with no folder, held sealed in memory for as long as
    /// this process lives. The caller has the store whose secrets they are, so no other process
    /// writes here. A key that did not seal them is refused, and then nothing is written.
    pub fn open(dir: Option<&Path>, key: SealKey) -> Result<Secrets, String> {
        Folder::open(dir, key).map(|f| Secrets(Arc::new(f)))
    }

    /// The fields of a version, for the session of a node that runs a workload with it.
    pub fn delivered(&self, secret: Id, version: u64) -> Result<Vec<SecretField>, NoValue> {
        let fields = self.0.values(secret, version)?;
        Ok(fields.into_iter().map(|(name, value)| SecretField { name, value }).collect())
    }

    /// The repository of a volume's backups and its key, for the session of the node that has it.
    pub fn repository(&self, tenant: Id, volume: &str) -> Result<Repository, String> {
        self.0.key().repository(tenant.0, volume).map_err(|e| e.to_string())
    }

    /// Who keeps the values, for admission.
    pub fn vault(&self) -> Arc<dyn Vault> {
        Arc::clone(&self.0) as Arc<dyn Vault>
    }

    /// How many versions are held, and how many of those the store does not name: a kill or a
    /// failed entry left them, or the store is a copy that is older than the values.
    pub fn figures(&self) -> [(&'static str, usize); 2] {
        let (held, unknown) = self.0.count();
        [("secret_versions_held", held), ("secret_versions_the_store_does_not_know", unknown)]
    }

    /// Answers a [`SecretChange`], or its plan, as an HTTP status and a body.
    pub async fn change(&self, admission: &Admission, token: &str, body: &[u8], plan: bool) -> (u16, Json) {
        let refused = |status: u16, code: &str, why: &str| (status, json!({"error": format!("error[{code}] {why}"), "code": code}));
        let bad = |why: &str| refused(400, "A0400", why);
        // The parser's own words may hold what was given, a value among it.
        let ask: SecretChange = match serde_json::from_slice(body) {
            Ok(a) => a,
            Err(e) => return bad(&format!("the body is not a change of a secret, at line {}, column {}", e.line(), e.column())),
        };
        if let Err(why) = well_formed(&ask) {
            return bad(&why);
        }
        let content = match serde_json::to_vec(&ask) {
            Ok(text) => self.0.key().request(&text),
            Err(e) => return refused(500, "S0500", &e.to_string()),
        };
        let mut values = ask.set.clone();
        for name in &ask.generate {
            match generated() {
                Ok(v) => values.insert(name.clone(), v),
                Err(why) => return refused(500, "S0500", &why),
            };
        }
        let field = |name: &String| Field::of(name, values[name].expose());
        let sealer = Given { folder: &self.0, values: &values };
        let asked = SecretAsk {
            tenant: ask.tenant,
            name: ask.name,
            request_id: ask.request_id.to_string(),
            content: std::array::from_fn(|i| content[i]),
            set: ask.set.keys().map(field).collect(),
            generate: ask.generate.iter().map(field).collect(),
            unset: ask.unset,
            imported: ask.imported,
            stage: ask.stage,
            destroy: ask.destroy,
            sealer: &sealer,
        };
        admission.secret(token, &asked, plan).await
    }
}

/// What a change may not say, whatever the secret is.
fn well_formed(ask: &SecretChange) -> Result<(), String> {
    let mut named = BTreeSet::new();
    if let Some(name) = ask.set.keys().chain(&ask.generate).chain(&ask.unset).find(|n| !named.insert(*n)) {
        return Err(format!("field {name} is named twice"));
    }
    if ask.destroy.is_some() && (!named.is_empty() || ask.stage || ask.imported) {
        return Err("destroy is asked for alone".into());
    }
    if ask.stage && named.is_empty() {
        return Err("stage makes a version and moves nothing to it, and no field is named".into());
    }
    if ask.imported && ask.set.is_empty() {
        return Err("imported says where the values come from, and none is given".into());
    }
    Ok(())
}

fn generated() -> Result<SecretValue, String> {
    const OF: &[u8; 62] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
    let mut out = Vec::with_capacity(GENERATED);
    while out.len() < GENERATED {
        let drawn: [u8; 64] = ng_crypto::random().map_err(|e| e.to_string())?;
        // Past the last whole 62 a byte would make some characters likelier than others.
        out.extend(drawn.iter().filter(|b| **b < 248).map(|b| OF[usize::from(b % 62)]).take(GENERATED - out.len()));
    }
    Ok(SecretValue::new(out))
}

/// The values one change gives.
struct Given<'a> {
    folder: &'a Folder,
    values: &'a BTreeMap<String, SecretValue>,
}

impl Sealer for Given<'_> {
    fn seal<'a>(&'a self, made: &'a Made) -> Sealing<'a> {
        Box::pin(async { tokio::task::block_in_place(|| self.keep(made)) })
    }
}

impl Given<'_> {
    fn keep(&self, made: &Made) -> Result<(), String> {
        let mut fields = self.values.clone();
        if !made.carried.is_empty() {
            let mut before = self.folder.values(made.secret, made.before).map_err(|e| format!("version {}: {e:?}", made.before))?;
            for name in &made.carried {
                fields.insert(name.clone(), before.remove(name).ok_or("a field is gone from the version before")?);
            }
        }
        self.folder.keep(made, &fields)
    }
}
