//! What a changeset may do to a volume that is on a node, and what its plan says of the data
//! (ADR 0006). Admission sees the store alone: whether the data is there, or was lost, is in the row
//! that says where the volume is, as its controller wrote it from what the node said.

use crate::eval::{Action, Ctx, Item, Values, listed};
use ng_authz::Sight;
use ng_kinds::{Effect, KindDef, Value, codes, display};
use ng_model::{FieldId, Id, Page, Row, State};

/// A class that this release does not build.
const CLASS: &str = "R0301";
/// What becomes of the data of a volume that is deleted.
const ASIDE: &str = "W0301";
/// A volume is made under the name of one whose data is still on a node.
const EMPTY: &str = "W0302";
/// The data of a lost volume is given up.
const GIVEN_UP: &str = "W0303";
/// A change of a workload that mounts a volume stops it before the next generation starts.
const GAP: &str = "W0304";

/// Nothing backs a volume up, and it asks for that.
const NO_BACKUP: &str = "W0305";

/// How long a deleted volume's data is kept (`ng_decide::times`).
const KEPT: &str = "7 days";

/// Where a volume is, by the row its controller wrote.
struct Place {
    node: String,
    state: String,
    replacement: i64,
}

fn text(def: &KindDef, row: &Row, field: &str) -> String {
    let value = def.field(field).map(|f| display(&f.ty, &def.read(f, row.fields.get(&f.id))));
    value.map(|v| v.as_str().map_or_else(|| v.to_string(), str::to_owned)).unwrap_or_default()
}

/// The live rows of a kind about an object.
fn about(cx: &Ctx<'_, '_>, object: Id, kind: Id) -> Result<Vec<Row>, String> {
    let (mut out, mut after) = (Vec::new(), None);
    loop {
        let p = cx.c.reader().about(object, Page { after: after.take(), limit: 0 }).map_err(|e| format!("the store's read failed: {e:?}"))?;
        out.extend(p.items.into_iter().filter(|r| r.kind == kind && r.state == State::Live));
        match p.next {
            Some(n) => after = Some(n),
            None => return Ok(out),
        }
    }
}

/// Whether a node's volume group has under a tenth free (`ng_decide::volumes::scarce`), as the node
/// said last. None: it has said nothing of one.
fn scarce(cx: &Ctx<'_, '_>, node: &str) -> Result<Option<bool>, String> {
    let Some(facts) = cx.c.kind_row(cx.c.root, "node_facts")? else { return Ok(None) };
    let Some(row) = cx.c.find(cx.c.root, facts.id, node)? else { return Ok(None) };
    let def = cx.c.def(&facts)?;
    let group = def.field("group").map(|f| display(&f.ty, &def.read(f, row.fields.get(&f.id)))).unwrap_or_default();
    Ok(group["used"].as_i64().zip(group["free"].as_i64()).map(|(used, free)| free < used.saturating_add(free) / 10))
}

fn int(values: &Values, id: Option<FieldId>) -> i64 {
    if let Some((Value::Int(n), _)) = id.and_then(|id| values.get(&id)) { *n } else { 0 }
}

pub(crate) fn judge(cx: &mut Ctx<'_, '_>, items: &[Item], sight: &Sight) -> Result<(), String> {
    let kind = |name: &str| cx.c.kind_row(cx.c.root, name);
    let (Some(volume), Some(places), Some(workload), Some(instance)) = (kind("volume")?, kind("volume_node")?, kind("workload")?, kind("instance")?) else { return Ok(()) };
    let def = cx.c.def(&places)?;
    let place = |row: &Row| Place { node: text(&def, row, "node"), state: text(&def, row, "state"), replacement: text(&def, row, "replacement").parse().unwrap_or(0) };
    // Read once for a changeset, and only for one that makes a volume.
    let mut all: Option<Vec<(String, String)>> = None;
    for it in items.iter().filter(|it| it.krow.id == volume.id) {
        let shown = |values: &Values, field: &str| it.def.field(field).and_then(|f| Some(display(&f.ty, &values.get(&f.id)?.0))).and_then(|v| v.as_str().map(str::to_owned)).unwrap_or_default();
        let (Action::Insert { values } | Action::Update { values, .. }) = &it.action else {
            if let Action::Delete { cur } = &it.action
                && let Some(at) = about(cx, cur.id, places.id)?.first().map(place)
            {
                // What a node has free is told to who reads the root alone (ADR 0022).
                let now = if sight.sees(cx.c, cx.c.root)? { scarce(cx, &at.node)? } else { None };
                let now = match now {
                    Some(true) => ". It has under a tenth free now, so this one goes as soon as its turn comes",
                    Some(false) => ". It has more than that free now",
                    None => "",
                };
                let msg = format!(
                    "node {} sets aside what it holds, and no command of this release brings that back: copy first what is to be kept. The node removes it {KEPT} later, or sooner while its volume group has under a tenth free, what was set aside first before the rest{now}. Until then its size is not free there",
                    at.node
                );
                cx.warn(ASIDE, "volume", &it.name, None, msg);
            }
            continue;
        };
        let class = shown(values, "class");
        if class != "pinned" {
            cx.reject(CLASS, "volume", &it.name, Some("class"), format!("the class {class} is not built in this release; a volume of the class pinned is on one node, and so is the workload that mounts it"));
            continue;
        }
        // Said when it is made so, and at no other put.
        let asks = |changed: &Vec<FieldId>| it.def.field("backup").is_some_and(|f| changed.contains(&f.id));
        let newly = if let Action::Update { changed, .. } = &it.action { asks(changed) } else { true };
        if newly && shown(values, "backup") == "on" {
            let msg = "nothing backs it up: this release makes no backup of any volume. Keep a copy elsewhere of what must not be lost, or write backup: off to say that you know";
            cx.warn(NO_BACKUP, "volume", &it.name, Some("backup"), msg.into());
        }
        let Action::Update { cur, old, changed, .. } = &it.action else {
            if all.is_none() {
                let rows = listed(cx.c, cx.tenant, places.id)?;
                all = Some(rows.iter().map(|r| (text(&def, r, "volume"), place(r).node)).collect());
            }
            if let Some((_, node)) = all.iter().flatten().find(|(of, _)| *of == it.name) {
                cx.warn(EMPTY, "volume", &it.name, None, format!("a volume of this name was deleted, and what it held is still on node {node}: that does not come along, and this one starts empty"));
            }
            continue;
        };
        let at = about(cx, cur.id, places.id)?.first().map(place);
        for field in ["size", "class"] {
            if let Some(at) = &at
                && it.def.field(field).is_some_and(|f| changed.contains(&f.id))
            {
                let msg = format!("it has its place on node {}, which may have made it already, and from then on the {field} of a volume does not change in this release: declare another volume as it should be, copy there what this one holds, if it holds anything, mount that one in its place, and delete this one", at.node);
                cx.reject("P0525", "volume", &it.name, Some(field), msg);
            }
        }
        let field = it.def.field("replacements").map(|f| f.id);
        let was = if let Some(Value::Int(n)) = field.and_then(|id| old.get(&id)) { *n } else { 0 };
        if int(values, field) <= was {
            continue;
        }
        let refused = match at {
            None => Some("it is on no node, so there is nothing to give up".to_owned()),
            Some(at) if at.state != "lost" => Some(format!("it is raised to give up the data of a volume that its node does not have any more, and node {} has not said so of this one", at.node)),
            Some(at) if int(values, field) <= at.replacement => Some(format!("its data was given up {} times: raise it above that", at.replacement)),
            Some(at) => {
                cx.warn(GIVEN_UP, "volume", &it.name, Some("replacements"), format!("node {} does not have its data any more, and that is given up: the node makes an empty volume in its place, and nothing brings the data back", at.node));
                None
            }
        };
        if let Some(why) = refused {
            cx.reject(codes::RANGE, "volume", &it.name, Some("replacements"), why);
        }
    }

    for it in items.iter().filter(|it| it.krow.id == workload.id) {
        let Action::Update { cur, values, old, changed } = &it.action else { continue };
        let Some(mounts) = it.def.field("mounts").map(|f| f.id) else { continue };
        let some = |v: Option<&Value>| if let Some(Value::List(m)) = v { !m.is_empty() } else { false };
        let mounted = some(old.get(&mounts)) || some(values.get(&mounts).map(|(v, _)| v));
        let starts = it.def.fields.iter().any(|f| f.effect != Effect::Live && changed.contains(&f.id));
        if mounted && starts && !about(cx, cur.id, instance.id)?.is_empty() {
            let ms = int(values, it.def.field("stop_grace").map(|f| f.id));
            let grace = if ms % 1000 == 0 { format!("{} s", ms / 1000) } else { format!("{ms} ms") };
            let msg = format!("it mounts a volume, which one instance has at a time: the one that runs is stopped first, for which it has {grace}, and nothing answers from then until the next one is ready");
            cx.warn(GAP, "workload", &it.name, None, msg);
        }
    }
    Ok(())
}
