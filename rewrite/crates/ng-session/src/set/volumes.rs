//! A volume that is on the node, until nothing of it is. What the node is to do is a word in the
//! item, and to be left out asks for nothing (ADR 0006): so a deleted one is sent for as long as the
//! store has a row that says where it is.
//!
//! **One that is made from a backup or of a copy is sent with that or not at all,** until the store has it as
//! there: a node that was sent it without would make it empty.

use super::backups::{No, backup_of, repository, target};
use super::{Area, Made, On};
use ng_control::{LeftOut, Seen, parse_id};
use ng_nodeproto::v1::{Delivers, Item, ItemId, MadeFrom, Volume, VolumeClass, Want};
use ng_secrets::Secrets;

pub(super) struct Volumes(pub Secrets);

impl Area for Volumes {
    fn root(&self) -> &'static str {
        "volume_node"
    }

    fn kinds(&self) -> &'static [&'static str] {
        &["volume", "backup_run", "backup_target", "secret"]
    }

    fn items(&self, on: &On<'_, '_>, fixed: &Seen) -> Result<Made, String> {
        let mut made = Made::default();
        made.from.extend(fixed.target);
        let Some(v) = fixed.target.map(|id| on.object(id)).transpose()?.flatten() else { return Ok(made) };
        let existing = fixed.text("contents") == "existing";
        let from = match (v.text("from_backup"), v.text("from_copy")) {
            _ if !v.live() || existing => Ok(None),
            ("", "") => Ok(None),
            _ if !on.delivers(Delivers::Restores) => Err("its node's release makes none from a backup or of a copy".to_owned()),
            ("", copy) => parse_id(copy).map(|volume| Some(MadeFrom::Copy { volume })).ok_or_else(|| format!("{copy} is no identity")),
            (..) => self.backup(on, &v, &mut made)?.map(Some),
        };
        let bytes = u64::try_from(v.int("size")).ok().filter(|_| on.delivers(Delivers::Volumes)).ok_or_else(|| "its node does not deliver volumes".to_owned());
        match bytes.and_then(|bytes| Ok((bytes, from?))) {
            Ok((bytes, from)) => made.items.push(Item::Volume(Volume {
                id: v.id,
                name: format!("{}/{}", on.look.path(v.tenant)?, v.name),
                class: VolumeClass::Pinned,
                bytes,
                existing,
                want: match fixed.text("state") {
                    _ if v.live() => Want::Here,
                    "removing" => Want::Gone,
                    _ => Want::Aside,
                },
                from,
            })),
            Err(why) => made.left_out.push(LeftOut { object: v.id, item: ItemId::Volume(v.id), why: format!("the volume {}: {why}", v.name) }),
        }
        Ok(made)
    }
}

impl Volumes {
    /// The backup that a volume is made from, where it is now.
    fn backup(&self, on: &On<'_, '_>, v: &Seen, made: &mut Made) -> Result<Result<MadeFrom, No>, String> {
        let run = on.look.refs(v, "from_backup")?.to.into_values().next().map(|id| on.object(id)).transpose()?.flatten();
        made.from.extend(run.iter().map(|run| run.id));
        let Some(backup) = run.and_then(|run| backup_of(&run, &v.name)) else { return Ok(Err(format!("the run {} has no backup of it", v.text("from_backup")))) };
        let target = match target(&self.0, on, made)? {
            Ok(target) => target,
            Err(why) => return Ok(Err(why)),
        };
        Ok(repository(&self.0, v.tenant, &v.name).map(|(repository, key)| MadeFrom::Backup { repository, key, target, backup }))
    }
}
