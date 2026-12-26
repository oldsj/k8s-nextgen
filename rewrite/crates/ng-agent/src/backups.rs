//! Runs of backups on this node (ADR 0006): what the set orders, and how each ended. What holds the
//! volumes still is this program under a word of its own, in a process of its own, and so is what lets
//! them go: neither may end with the agent.
//!
//! **This release runs none.** The node does not say that it delivers them, so no order comes.

use crate::node::Node;
use crate::volumes::Volumes;
use ng_nodeproto::v1::{Backup, BackupState};
use std::ffi::OsString;
use std::sync::Arc;

const NOT_HERE: &str = "this release makes no backups";

pub struct Backups;

impl Backups {
    pub fn new(_: &Arc<Node>, _: &Arc<Volumes>) -> Result<Backups, String> {
        Ok(Backups)
    }

    /// Whether this node runs them, which it says of itself.
    pub fn kept(&self) -> bool {
        false
    }

    /// The runs that a new set asks for.
    pub fn set<'a>(&self, _: impl Iterator<Item = &'a Backup>) {}

    /// How each run stands that the set asks for.
    pub fn states(&self) -> Vec<BackupState> {
        Vec::new()
    }
}

pub fn freeze(_: impl Iterator<Item = OsString>) -> Result<(), String> {
    Err(NOT_HERE.to_owned())
}

pub fn thaw(_: impl Iterator<Item = OsString>) -> Result<(), String> {
    Err(NOT_HERE.to_owned())
}
