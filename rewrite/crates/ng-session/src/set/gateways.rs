//! A gateway of the node: where it listens. Its part is made again with every tenant and every route
//! that it serves, so what it serves can be made from the same part.

use super::{Area, Made, On};
use ng_control::{LeftOut, Seen};
use ng_nodeproto::v1::{Gateway, Item, ItemId};

pub(super) struct Gateways;

impl Area for Gateways {
    fn root(&self) -> &'static str {
        "gateway"
    }

    fn kinds(&self) -> &'static [&'static str] {
        &["tenant", "route"]
    }

    fn items(&self, on: &On<'_, '_>, gateway: &Seen) -> Result<Made, String> {
        let mut made = Made::default();
        // A route that names no gateway refers to nothing that says who serves it: its tenant does,
        // as a tenant with none does by the one above.
        for tenant in on.look.every("tenant")? {
            if on.look.gateway_of(tenant.id)? == Some(gateway.id) {
                made.from.insert(tenant.id);
            }
        }
        match gateway.text("address").parse() {
            Ok(address) => made.items.push(Item::Gateway(Gateway { id: gateway.id, address, root: None })),
            Err(_) => made.left_out.push(LeftOut { object: gateway.id, item: ItemId::Gateway(gateway.id), why: format!("the gateway {}: its address is none", gateway.name) }),
        }
        Ok(made)
    }
}
