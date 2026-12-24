//! What an instance on the node may reach of other workloads. An item for each caller and callee,
//! which changes as the callee's instances come and go and restarts nothing.

use super::instances::port;
use super::{Area, Made, On};
use ng_control::{LeftOut, Seen, parse_id};
use ng_model::Id;
use ng_nodeproto::v1::{Call, Callee, Delivers, Item, ItemId};
use std::collections::BTreeSet;

pub(super) struct Calls;

/// The instances of a workload that are on a node, for who reaches them. All of them are in `from`.
pub(super) fn instances(on: &On<'_, '_>, workload: Id, from: &mut BTreeSet<Id>) -> Result<Vec<Seen>, String> {
    let all = on.look.referring(workload, "instance", "workload")?;
    from.extend(all.iter().map(|i| i.id));
    // None of these is on a node.
    Ok(all.into_iter().filter(|i| !matches!(i.text("state"), "stopped" | "held" | "waiting")).collect())
}

impl Area for Calls {
    fn root(&self) -> &'static str {
        "placement"
    }

    fn kinds(&self) -> &'static [&'static str] {
        &["instance", "workload"]
    }

    fn items(&self, on: &On<'_, '_>, p: &Seen) -> Result<Made, String> {
        let mut made = Made::default();
        made.from.extend(p.target);
        let Some(workload) = p.target.map(|id| on.object(id)).transpose()?.flatten() else { return Ok(made) };
        let Some(caller) = parse_id(p.text("instance")) else { return Ok(made) };
        let calls = on.look.refs(&workload, "calls")?;
        made.waits.extend(calls.waits);
        for (name, callee) in calls.to {
            made.from.insert(callee);
            let Some(to) = on.object(callee)? else { continue };
            let mut leave = |why| made.left_out.push(LeftOut { object: workload.id, item: ItemId::Call { caller, callee }, why });
            if !on.delivers(Delivers::Calls) {
                leave(format!("the call to {name}: its node does not deliver calls"));
                continue;
            }
            let mut at = Vec::new();
            for i in instances(on, callee, &mut made.from)? {
                match i.text("address").parse() {
                    Ok(address) => at.push(Callee { instance: i.id, address }),
                    Err(_) => leave(format!("the call to {name}: its instance {} has no address that can be sent", i.name)),
                }
            }
            let ports = to.value("ports").as_array().into_iter().flatten().map(|p| port(&p["port"])).collect::<Option<Vec<_>>>();
            match (name.parse(), ports) {
                (Ok(name), Some(ports)) => made.items.push(Item::Call(Call { caller, callee, name, ports, at })),
                (_, _) => leave(format!("the call to {name}: it has no name or no ports that can be sent")),
            }
        }
        Ok(made)
    }
}
