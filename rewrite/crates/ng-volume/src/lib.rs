//! A node's volumes: LVM, labels, mounts (ADR 0006). Blocking calls, each safe to repeat. No disk
//! that holds anything is ever written.
//!
//! This is the seam: the call answers "declared, not built" until B9.
#![forbid(unsafe_code)]

use ng_nodeproto::v1::{Fault, Volume};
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
