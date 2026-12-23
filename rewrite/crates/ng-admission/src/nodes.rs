//! The end of a node that has joined (ADR 0014). One entry, in the name of whoever asks, retires the
//! node's object, marks the record of its session as removed, with its key in it, and ends what it
//! said of itself. The rows of its work and its volumes stand and refer to its identity still, which
//! no other node ever has: their controllers find the node removed, and decide.

use crate::decide::{changed, on};
use crate::enrol::tombstone;
use ng_authz::{Catalog, Reply, id_text, refusal};
use ng_kinds::Value;
use ng_model::{Class, Id, Row, RowOp};
use serde_json::{Map, Value as Json, json};
use std::collections::{BTreeMap, BTreeSet};

pub(crate) const KIND: &str = "node";
const SESSION: &str = "node_session";
/// The state of the session's record of a node that was removed. Whoever proves the key in it is told
/// so, and a node that joins is never found by it.
const REMOVED: &str = "removed";

/// What ends with a node, and what the answer says of its machine.
pub(crate) struct Ends {
    pub rows: Vec<RowOp>,
    pub reply: Json,
}

/// Whether a node has joined.
pub(crate) fn joined(c: &Catalog<'_>, node: &Row) -> Result<bool, String> {
    Ok(on(c, node)?.iter().any(|(kind, ..)| kind == SESSION))
}

/// What ends with a live node beside its object. Err: the refusal, while a gateway or another object
/// that a person declared names the node (A0105).
pub(crate) fn ends(c: &Catalog<'_>, node: &Row) -> Result<Result<Ends, Reply>, String> {
    let (mut rows, mut named) = (Vec::new(), Vec::new());
    // By the identity of the workload or the volume.
    let (mut stops, mut volumes) = (BTreeSet::new(), BTreeSet::new());
    for (kind, def, row) in on(c, node)? {
        match kind.as_str() {
            _ if row.class == Class::Declared => named.push(format!("{kind} {}", row.name)),
            SESSION => {
                let (krow, _) = c.kind_of(&row)?;
                let removed = Map::from_iter([("state".to_owned(), json!(REMOVED))]);
                let made = changed(krow, def, row, &removed, &BTreeSet::new()).map_err(|_| "the record of its session cannot be ended")?;
                rows.push(made.op);
            }
            "node_facts" => rows.push(tombstone(&row, row.writer)),
            "placement" => stops.extend(row.target),
            "volume_node" => {
                let state = def.field("state").map_or(Value::Absent, |f| def.read(f, row.fields.get(&f.id)));
                volumes.extend(row.target.filter(|_| state != Value::Str("lost".to_owned())));
            }
            _ => {}
        }
    }
    if !named.is_empty() {
        let (all, them) = (named.join(", "), if named.len() == 1 { "it" } else { "them" });
        return Ok(Err(refusal(409, "A0105", &format!("node {} is named by {all}; change or delete {them} first. Nothing was changed", node.name))));
    }
    let reply = json!({"stops": told(c, &stops)?, "volumes": told(c, &volumes)?});
    Ok(Ok(Ends { rows, reply }))
}

/// These objects as the answer has each, by tenant and name.
fn told(c: &Catalog<'_>, of: &BTreeSet<Id>) -> Result<Vec<Json>, String> {
    let mut out = BTreeMap::new();
    for id in of {
        let Some(row) = c.get(*id)? else { continue };
        let tenant = c.tenant_path(row.tenant)?;
        let said = json!({"tenant": tenant, "name": row.name, "id": id_text(*id)});
        out.insert((tenant, row.name, *id), said);
    }
    Ok(out.into_values().collect())
}
