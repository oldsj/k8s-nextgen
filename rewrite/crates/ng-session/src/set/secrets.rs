//! The secrets of a node's instances: where each goes, the login of a registry, and the values of
//! those versions and of no others. A node with nothing that reads a secret is sent none of it.

use super::{Area, Made, On};
use ng_control::{LeftOut, Seen, meant};
use ng_kinds::image;
use ng_model::Id;
use ng_nodeproto::bounded::{Secret, UpTo};
use ng_nodeproto::v1::{Delivers, Item, ItemId, RegistryLogin, SecretAt, SecretField, SecretTo, SecretVersion};
use ng_secrets::{NoValue, Secrets};
use serde_json::Value as Json;
use std::collections::BTreeSet;

pub(super) struct Values(pub Secrets);

impl Area for Values {
    fn root(&self) -> &'static str {
        "placement"
    }

    fn kinds(&self) -> &'static [&'static str] {
        &["workload", "registry"]
    }

    fn items(&self, on: &On<'_, '_>, p: &Seen) -> Result<Made, String> {
        let mut made = Made::default();
        made.from.extend(p.target);
        let Some(workload) = p.target.map(|id| on.object(id)).transpose()?.flatten().filter(|_| on.delivers(Delivers::Secrets)) else { return Ok(made) };
        let mut read: BTreeSet<(Id, u64)> = list(p).filter_map(|s| version(p, s["secret"].as_str()?)).collect();
        read.extend(login(on, p, &workload, &mut made)?.map(|l| (l.secret, l.version)));
        for (secret, version) in read {
            let field = |f: ng_secrets::SecretField| Some(SecretField { name: f.name, value: Secret::new(f.value.expose().to_vec())? });
            let why = match self.0.delivered(secret, version) {
                Ok(fields) => match fields.into_iter().map(field).collect() {
                    Some(fields) => {
                        made.items.push(Item::SecretVersion(SecretVersion { secret, version, fields }));
                        continue;
                    }
                    None => "a field of it is longer than one that is sent".to_owned(),
                },
                Err(NoValue::Missing) => "its value is not here (R0501)".to_owned(),
                Err(NoValue::Failed(why)) => format!("its value does not open (R0501): {why}"),
            };
            made.again = true;
            made.left_out.push(LeftOut { object: secret, item: ItemId::SecretVersion { secret, version }, why });
        }
        Ok(made)
    }
}

fn list(p: &Seen) -> impl Iterator<Item = &Json> {
    p.value("secrets").as_array().into_iter().flatten()
}

/// The secret that a name in the placement means, and the version it was placed with.
fn version(p: &Seen, name: &str) -> Option<(Id, u64)> {
    Some((meant(p, "secret", name)?, p.value("secret_versions")[name].as_u64()?))
}

/// Where each of the placement's secrets goes. None: one of them cannot be sent.
pub(super) fn of(on: &On<'_, '_>, p: &Seen, made: &mut Made) -> Result<Option<Vec<SecretAt>>, String> {
    let mut out = Vec::new();
    for s in list(p) {
        let given = |name: &str| s[name].as_str().filter(|t| !t.is_empty()).map(str::to_owned);
        let Some((secret, version)) = given("secret").and_then(|name| version(p, &name)) else { return Ok(None) };
        let field = given("field");
        if given("deliver").as_deref() != Some("environment") {
            let owner = s["user"].as_u64().map(|n| u32::try_from(n).ok().and_then(UpTo::new));
            let mode = given("mode").and_then(|m| u32::from_str_radix(&m, 8).ok()).and_then(UpTo::new);
            let (Some(path), Some(mode), false) = (given("path"), mode, owner == Some(None)) else { return Ok(None) };
            out.push(SecretAt { secret, version, field, to: SecretTo::File { path, mode, owner: owner.flatten() } });
            continue;
        }
        let fields = match field {
            Some(field) => vec![field],
            // Each is a variable of its own. Which fields a version has never changes, and the
            // store tells it whether the value is here or not.
            None => {
                made.from.insert(secret);
                let row = on.object(secret)?;
                let entry = row.iter().flat_map(|r| r.value("versions").as_array()).flatten().find(|e| e["n"].as_u64() == Some(version));
                let Some(fields) = entry.and_then(|e| e["fields"].as_str()) else { return Ok(None) };
                fields.split(',').map(str::to_owned).collect()
            }
        };
        out.extend(fields.into_iter().map(|f| SecretAt { secret, version, to: SecretTo::Variable(given("variable").unwrap_or_else(|| f.clone())), field: Some(f) }));
    }
    Ok(Some(out))
}

/// The login that a placement's image is asked for with: that of the registry its workload names
/// now, so a new password reaches what runs. The workload may name another image already, at
/// another registry, and what still runs is then sent no login: it would go to a host that it was
/// not declared for.
pub(super) fn login(on: &On<'_, '_>, p: &Seen, workload: &Seen, made: &mut Made) -> Result<Option<RegistryLogin>, String> {
    let named = on.look.refs(workload, "registry")?;
    made.waits.extend(named.waits);
    let Some(id) = named.to.into_values().next() else { return Ok(None) };
    made.from.insert(id);
    let Some(registry) = on.object(id)?.filter(|r| r.live()) else { return Ok(None) };
    if !image::covers(registry.text("address"), image::image(p.text("image")).0) {
        return Ok(None);
    }
    let password = on.look.refs(&registry, "password")?.to.into_iter().next();
    let version = password.and_then(|(name, secret)| Some((secret, registry.value("secret_versions")[name].as_u64()?)));
    let Some((secret, version)) = version else { return Ok(None) };
    Ok(Some(RegistryLogin { user: registry.text("user").to_owned(), secret, version, field: registry.text("field").to_owned() }))
}
