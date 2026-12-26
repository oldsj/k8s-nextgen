//! The runs of backups that a node is to carry out, each until the store has its end (ADR 0006). What
//! a run is of is in its record. The target, its login and the repositories' keys come from beside it,
//! and are in no row that a tenant reads.

use super::{Area, Made, On};
use ng_control::{LeftOut, Named, Seen, parse_id};
use ng_model::{Hash, Id};
use ng_nodeproto::bounded::{AtMost, Repository, Secret};
use ng_nodeproto::v1::{Backup, Delivers, Item, ItemId, Member, Part, RepositoryKey, Target};
use ng_secrets::{NoValue, Secrets};
use serde_json::Value as Json;

pub(super) struct Backups(pub Secrets);

impl Area for Backups {
    fn root(&self) -> &'static str {
        "backup_run"
    }

    fn kinds(&self) -> &'static [&'static str] {
        &["backup_target", "secret"]
    }

    fn items(&self, on: &On<'_, '_>, run: &Seen) -> Result<Made, String> {
        let mut made = Made::default();
        if run.text("state") != "ordered" {
            return Ok(made);
        }
        let backup = if on.delivers(Delivers::Backups) { self.backup(on, run, &mut made)? } else { Err("its node makes no backups".to_owned()) };
        match backup {
            Ok(backup) => made.items.push(Item::Backup(backup)),
            Err(why) => made.left_out.push(LeftOut { object: run.target.unwrap_or(run.id), item: ItemId::Backup(run.id), why: format!("the run {}: {why}", run.name) }),
        }
        Ok(made)
    }
}

/// Why something is not sent.
pub(super) type No = String;

impl Backups {
    fn backup(&self, on: &On<'_, '_>, run: &Seen, made: &mut Made) -> Result<Result<Backup, No>, String> {
        let target = match target(&self.0, on, made)? {
            Ok(target) => target,
            Err(why) => return Ok(Err(why)),
        };
        let mut members = Vec::new();
        for m in run.value("members").as_array().into_iter().flatten() {
            match self.member(on, run, m)? {
                Ok(member) => members.push(member),
                Err(why) => return Ok(Err(why)),
            }
        }
        let Some(members) = AtMost::new(members) else { return Ok(Err("it has more volumes than one run holds".to_owned())) };
        Ok(Ok(Backup { run: run.id, tenant: run.tenant, ordered_at_ms: run.int("ordered_at"), target, members }))
    }

    /// A volume of a run, as the run's record names it.
    fn member(&self, on: &On<'_, '_>, run: &Seen, m: &Json) -> Result<Result<Member, No>, String> {
        let name = m["name"].as_str().unwrap_or_default();
        let Some(volume) = m["volume"].as_str().and_then(parse_id) else { return Ok(Err(format!("its record names no volume for {name}"))) };
        // With it the node never makes a repository anew. So one that is known and does not read sends
        // no order at all.
        let row = on.look.named_in(run.tenant, "volume_backup", name)?.filter(|r| r.target == Some(volume));
        let newest = match row.as_ref().map(|r| r.text("newest")) {
            None => return Ok(Err(format!("nothing is kept of the backups of volume {name}"))),
            Some("") => None,
            Some(newest) => {
                let record = on.look.named_in(run.tenant, "backup_run", newest)?;
                match record.and_then(|r| backup_of(&r, name)) {
                    Some(hash) => Some(hash),
                    None => return Ok(Err(format!("the record {newest} of the newest backup of volume {name} does not name it"))),
                }
            }
        };
        Ok(repository(&self.0, run.tenant, name).map(|(repository, key)| Member { volume, repository, key, newest, read: m["read"].as_str().and_then(part) }))
    }
}

/// The target as it is declared now, with its login.
pub(super) fn target(secrets: &Secrets, on: &On<'_, '_>, made: &mut Made) -> Result<Result<Target, No>, String> {
    let Some(row) = on.look.named("backup_target", "default")? else {
        made.waits.insert(Named { tenant: on.look.root, kind: "backup_target".into(), name: "default".into() });
        return Ok(Err("there is no backup target".to_owned()));
    };
    made.from.insert(row.id);
    let named = on.look.refs(&row, "credential")?;
    made.waits.extend(named.waits);
    let version = named.to.into_iter().next().and_then(|(name, secret)| Some((secret, row.value("secret_versions")[name].as_u64()?)));
    let Some((secret, version)) = version else { return Ok(Err("the secret with the target's login is not there".to_owned())) };
    let fields = match secrets.delivered(secret, version) {
        Ok(fields) => fields,
        Err(no) => {
            made.again = true;
            return Ok(Err(match no {
                NoValue::Missing => "the value of the target's login is not here (R0501)".to_owned(),
                NoValue::Failed(why) => format!("the value of the target's login does not open (R0501): {why}"),
            }));
        }
    };
    let field = |name: &str| fields.iter().find(|f| f.name == name).map(|f| f.value.expose().to_vec());
    let user = field("username").and_then(|v| String::from_utf8(v).ok());
    let (Some(user), Some(password)) = (user, field("password").and_then(Secret::new)) else {
        return Ok(Err("the target's login has no field username, or no password of 1 to 4096 bytes".to_owned()));
    };
    let Ok(address) = row.text("address").parse() else { return Ok(Err("the target's address is not one that is sent".to_owned())) };
    Ok(Ok(Target { address, user, password, ca: Some(row.text("ca").to_owned()).filter(|ca| !ca.is_empty()) }))
}

/// The repository of a tenant's volumes of one name, with its key.
pub(super) fn repository(secrets: &Secrets, tenant: Id, name: &str) -> Result<(Repository, RepositoryKey), No> {
    let of = secrets.repository(tenant, name).map_err(|why| format!("the repository of volume {name}: {why}"))?;
    of.name.parse::<Repository>().ok().zip(RepositoryKey::new(of.key.to_vec())).ok_or_else(|| format!("the repository of volume {name} has no name or key that is sent"))
}

/// The identifier that a run's record has for the backup of a volume of this name. The run may be of
/// another that had it, whose backup this one was made from.
pub(super) fn backup_of(run: &Seen, name: &str) -> Option<Hash> {
    let all = run.value("members").as_array()?;
    let hex = all.iter().find(|m| m["name"] == name)?["backup"].as_str()?;
    serde_json::from_value(Json::String(hex.to_owned())).ok()
}

/// `n/of`, as a record has it.
fn part(text: &str) -> Option<Part> {
    let (n, of) = text.split_once('/')?;
    Some(Part { n: n.parse().ok()?, of: of.parse().ok()? })
}
