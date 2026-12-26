//! `nextgen raise`: this machine taken to a newer bundle (ADR 0020).

use crate::Out;
use crate::args::Args;
use crate::fail::Fail;

/// Whether this release has it.
pub const HERE: bool = false;

pub fn raise(_: &Args, _: &mut Out) -> Result<u8, Fail> {
    Err(Fail::usage("this release does not have it"))
}
