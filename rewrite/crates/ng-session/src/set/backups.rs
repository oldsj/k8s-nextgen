//! The runs of backups that a node is to carry out, each until the store has its end (ADR 0006). This
//! release sends none.

use super::{Area, Made, On};
use ng_control::Seen;

pub(super) struct Backups;

impl Area for Backups {
    fn root(&self) -> &'static str {
        "backup_run"
    }

    fn kinds(&self) -> &'static [&'static str] {
        &[]
    }

    fn items(&self, _: &On<'_, '_>, _: &Seen) -> Result<Made, String> {
        Ok(Made::default())
    }
}
