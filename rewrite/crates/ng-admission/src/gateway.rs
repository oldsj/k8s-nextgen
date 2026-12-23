//! Which gateway serves a route: the one it names, else that of the nearest tenant above it.

use ng_authz::Catalog;
use ng_kinds::Value;
use ng_model::Id;
use ng_storeapi::Reader;

/// The gateway of a route, or, given a tenant, of its routes that name none. None: no gateway serves
/// it. One that is named and not there is no reason to go on to the next.
pub fn gateway_of(r: &dyn Reader, of: Id) -> Result<Option<Id>, String> {
    let c = Catalog::open(r)?;
    let kind = c.kind_row(c.root, "gateway")?.ok_or("there is no gateway kind")?.id;
    let mut at = of;
    loop {
        let row = c.get(at)?.ok_or("a route or a tenant is missing")?;
        let def = c.kind_of(&row)?.1;
        if let Some(Value::Str(name)) = def.field("gateway").map(|f| def.read(f, row.fields.get(&f.id))).filter(|v| *v != Value::Absent) {
            return Ok(c.find(c.root, kind, &name)?.map(|g| g.id));
        }
        if at == c.root {
            return Ok(None);
        }
        at = row.tenant;
    }
}
