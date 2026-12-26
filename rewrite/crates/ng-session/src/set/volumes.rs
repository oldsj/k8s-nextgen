//! A volume that is on the node, until nothing of it is. What the node is to do is a word in the
//! item, and to be left out asks for nothing (ADR 0006): so a deleted one is sent for as long as the
//! store has a row that says where it is.

use super::{Area, Made, On};
use ng_control::{LeftOut, Seen};
use ng_nodeproto::v1::{Delivers, Item, ItemId, Volume, VolumeClass, Want};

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
        let Some(v) = fixed.target.map(|id| on.object(id)).transpose()?.flatten() else { return Ok(made) };
        match u64::try_from(v.int("size")) {
            Ok(bytes) if on.delivers(Delivers::Volumes) => made.items.push(Item::Volume(Volume {
                id: v.id,
                name: format!("{}/{}", on.look.path(v.tenant)?, v.name),
                class: VolumeClass::Pinned,
                bytes,
                existing: fixed.text("contents") == "existing",
                want: match fixed.text("state") {
                    _ if v.live() => Want::Here,
                    "removing" => Want::Gone,
                    _ => Want::Aside,
                },
                from: None,
            })),
            _ => made.left_out.push(LeftOut { object: v.id, item: ItemId::Volume(v.id), why: format!("the volume {}: its node does not deliver volumes", v.name) }),
        }
        Ok(made)
    }
}
