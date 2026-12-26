//! The commands about backups.

use crate::Out;
use crate::args::Args;
use crate::fail::Fail;

/// Whether this release has them.
pub const HERE: bool = false;

pub fn now(_: &Args, _: &mut Out) -> Result<u8, Fail> {
    Err(Fail::usage("this release does not have it"))
}

pub fn list(_: &Args, _: &mut Out) -> Result<u8, Fail> {
    Err(Fail::usage("this release does not have it"))
}
