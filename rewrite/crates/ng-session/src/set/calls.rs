//! What each instance on the node may reach of other workloads. An item for each caller and
//! callee, which changes as the callee's instances come and go and restarts nothing.

use super::instances::port;
use super::{Area, Made, delivers};
use ng_control::{LeftOut, Look, parse_id};
use ng_model::Id;
use ng_nodeproto::v1::{Call, Callee, Item, ItemId};

pub(super) struct Calls;

impl Area for Calls {
    fn kinds(&self) -> &'static [&'static str] {
        &["placement", "instance", "workload", "node_facts"]
    }

    fn items(&self, look: &Look<'_>, node: Id) -> Result<Made, String> {
        let mut made = Made::default();
        let (delivered, facts) = delivers(look, node, "calls")?;
        made.from.extend(facts);
        for p in look.placed_on(node)? {
            made.from.insert(p.id);
            let Some(workload) = p.target.map(|id| look.object(id)).transpose()?.flatten() else { continue };
            made.from.insert(workload.id);
            let Some(caller) = parse_id(p.text("instance")) else { continue };
            let calls = look.refs(&workload, "calls")?;
            made.waits.extend(calls.waits);
            for (name, callee) in calls.to {
                made.from.insert(callee);
                let Some(to) = look.object(callee)? else { continue };
                let mut leave = |why| made.left_out.push(LeftOut { object: workload.id, item: ItemId::Call { caller, callee }, why });
                if !delivered {
                    leave(format!("the call to {name}: its node does not deliver calls"));
                    continue;
                }
                let mut at = Vec::new();
                for i in look.referring(callee, "instance", "workload")? {
                    made.from.insert(i.id);
                    if i.text("state") == "stopped" {
                        continue;
                    }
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
        }
        Ok(made)
    }
}
