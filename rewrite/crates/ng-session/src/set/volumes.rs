//! A volume that is fixed on the node, for as long as it is declared. Once it is deleted the node
//! is asked for it no longer, and sets its data aside (ADR 0006).

use super::{Area, Made, On};
use ng_control::{LeftOut, Seen};
use ng_nodeproto::v1::{Item, ItemId, Volume, VolumeClass};

pub(super) struct Volumes;

impl Area for Volumes {
    fn root(&self) -> &'static str {
        "volume_node"
    }

    fn kinds(&self) -> &'static [&'static str] {
        &["volume"]
    }

    fn items(&self, on: &On<'_, '_>, fixed: &Seen) -> Result<Made, String> {
        let mut made = Made::default();
        made.from.extend(fixed.target);
        let Some(v) = fixed.target.map(|id| on.object(id)).transpose()?.flatten().filter(|v| v.live()) else { return Ok(made) };
        match u64::try_from(v.int("size")) {
            Ok(bytes) if on.delivers("volumes") => {
                let existing = fixed.text("contents") == "existing";
                made.items.push(Item::Volume(Volume { id: v.id, class: VolumeClass::Pinned, bytes, existing }));
            }
            _ => made.left_out.push(LeftOut { object: v.id, item: ItemId::Volume(v.id), why: format!("the volume {}: its node does not deliver volumes", v.name) }),
        }
        Ok(made)
    }
}
