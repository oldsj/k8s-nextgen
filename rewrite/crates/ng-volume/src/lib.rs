//! A node's volumes: LVM, labels, mounts (ADR 0006). Blocking calls, each safe to repeat. No disk
//! that holds anything is ever written.
//!
//! This is the seam: each call answers "declared, not built" until B9.
#![forbid(unsafe_code)]

use ng_model::Id;
use ng_nodeproto::v1::{Fault, Volume, VolumeState};
use std::path::PathBuf;

/// A volume that is ready to be put into an instance.
#[derive(Clone, Debug)]
pub struct Mounted {
    pub at: PathBuf,
}

/// Makes the volume when it is new, finds it when it is `existing`, and mounts it.
pub fn ensure(_volume: &Volume) -> Result<Mounted, Fault> {
    Err(Fault::not_built())
}

/// Every volume on this machine that has the cluster's label, for a report.
pub fn found() -> Result<Vec<VolumeState>, Fault> {
    Err(Fault::not_built())
}

/// Unmounts a deleted volume and keeps it aside, with all it holds.
pub fn set_aside(_id: Id) -> Result<(), Fault> {
    Err(Fault::not_built())
}
