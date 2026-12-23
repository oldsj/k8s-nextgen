//! Sealed values and their versions: set, generate, import, roll. A value leaves this crate only
//! inside a node's session.
//!
//! This is the seam: each call answers "declared, not built" until B8.
#![forbid(unsafe_code)]

use ng_apitypes::SecretValue;
use ng_crypto::SealKey;
use ng_model::Id;
use std::path::Path;

const NOT_BUILT: &str = "declared, not built (P0525)";

/// The sealed values of the cluster's secrets. Cheap to clone.
#[derive(Clone)]
pub struct Secrets(());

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
    /// The values sealed under this folder. A key that did not seal them is refused, and then
    /// nothing is written.
    pub fn open(_dir: &Path, _key: &SealKey) -> Result<Secrets, String> {
        Err(NOT_BUILT.to_owned())
    }

    /// The fields of a version, for the session of a node that runs a workload with it.
    pub fn delivered(&self, _secret: Id, _version: u64) -> Result<Vec<SecretField>, NoValue> {
        Err(NoValue::Failed(NOT_BUILT.to_owned()))
    }
}
