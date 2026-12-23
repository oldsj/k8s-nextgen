//! Install, join and remove: check everything, then change. Declared, not built (P0525).
//!
//! The caller runs as root and shows what is said. Each of the three may be given again after it
//! stopped, and does only what is left to do.
#![forbid(unsafe_code)]

use ng_apitypes::{Applied, Changes, NodeAdded};
use std::net::IpAddr;
use std::path::{Path, PathBuf};

/// The way to the API of the cluster that is being made, which the command line has.
pub trait Cluster {
    fn apply(&self, changes: &Changes) -> Result<Applied, String>;
    fn node_add(&self, name: &str) -> Result<NodeAdded, String>;
    /// Whether the control plane answers.
    fn ready(&self) -> bool;
}

/// A cluster on this machine, up to its first changeset: the cluster's own domain, a gateway and a
/// tenant.
#[derive(Clone, Debug)]
pub struct Install {
    /// The unpacked bundle.
    pub bundle: PathBuf,
    /// The cluster's name. Its own domain is below `.internal`.
    pub cluster: String,
    /// Who gets the first token, an admin of the root.
    pub person: String,
    /// Where the API and the gateway listen. None: the machine's one address.
    pub address: Option<IpAddr>,
    /// Where volumes go, in the words of `ng-agent volume-group --on`: a disk, or `file:SIZE`. None: this
    /// node keeps none.
    pub volumes: Option<String>,
}

/// What an install left.
#[derive(Clone, Debug)]
pub struct Installed {
    /// The file with the person's token, which only its owner reads.
    pub credential: PathBuf,
    /// The pin of the cluster's authority.
    pub authority: String,
    /// The first changeset. None: it was there already.
    pub applied: Option<Applied>,
}

#[derive(Clone, Debug, Default)]
pub struct Remove {
    /// The cluster's name, as the person typed it back: then the store, the keys and all that instances
    /// and volumes left go too. None: they stay, and an install goes on from them.
    pub purge: Option<String>,
}

/// What a person is told while it goes on, in order.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Said {
    /// A requirement that the machine meets.
    Met(String),
    /// A step that begins.
    Begins(String),
    /// It is done, or was done before.
    Done(String),
}

/// A requirement that the machine does not meet, and what to do about it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Missing {
    pub what: String,
    pub fix: String,
}

/// Why it stopped.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Stopped {
    /// Every one of them. Nothing was changed.
    Missing(Vec<Missing>),
    /// `again`: the same command goes on from there.
    Failed { step: String, why: String, again: bool },
}

fn not_built(step: &str) -> Stopped {
    Stopped::Failed { step: step.to_owned(), why: "declared, not built (P0525)".to_owned(), again: false }
}

pub fn install(_ask: &Install, _api: &dyn Cluster, _say: &mut dyn FnMut(Said)) -> Result<Installed, Stopped> {
    Err(not_built("install"))
}

/// Makes this machine the node that the join file is for.
pub fn join(_file: &Path, _say: &mut dyn FnMut(Said)) -> Result<(), Stopped> {
    Err(not_built("join"))
}

/// Takes from this machine what an install or a join put there.
pub fn remove(_ask: &Remove, _say: &mut dyn FnMut(Said)) -> Result<(), Stopped> {
    Err(not_built("remove"))
}
