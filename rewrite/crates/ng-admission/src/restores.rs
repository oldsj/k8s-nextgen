//! What a changeset may do while volumes come back from a run of backups (ADR 0006).
//!
//! **A volume is made from a run once, and says so for as long as it is there:** which one is given
//! when it is made, and only another volume in its place comes from another. **It is being made** until
//! the store has it as there, and for so long no workload of its tenant is let go of its hold: one that
//! mounts a volume that is whole would start, and write, beside one that is not.

use crate::decide::volumes_left;
use crate::eval::{Action, Ctx, Item, Values, each};
use crate::volumes::{about, has_target, text};
use ng_authz::{Catalog, Sight, parse_id};
use ng_kinds::{KindDef, SubField, Value, codes, display};
use ng_model::{Id, Row, State};
use std::collections::BTreeMap;

/// A put says nothing of the hold that stands.
const HOLD_LEFT_OUT: &str = "P0523";
/// A hold is lifted while volumes are being made from a run.
const NOT_WHOLE: &str = "P0530";
/// The run's node cannot make the volume.
const NOT_THERE: &str = "P0531";
/// Another restore of the volume goes on.
const GOES_ON: &str = "R0309";
/// The cluster records it, and nobody writes it.
const RECORDED: &str = "P0544";
const NO_TARGET: &str = "R0904";

pub(crate) const REPLACE: &str = "replace";

type Refusal = (&'static str, String, String);

fn string(def: &KindDef, values: &Values, field: &str) -> String {
    match def.field(field).and_then(|f| values.get(&f.id)) {
        Some((Value::Str(s), _)) => s.clone(),
        Some(_) | None => String::new(),
    }
}

fn number(def: &KindDef, row: &Row, field: &str) -> i64 {
    if let Some(Value::Int(n)) = def.field(field).map(|f| def.read(f, row.fields.get(&f.id))) { n } else { 0 }
}

/// Judges what a put says that a volume is made from, and records on it the node of that run, where it
/// is made. One that is there keeps both, whether the put names them or not.
pub(crate) fn origin(c: &Catalog<'_>, tenant: Id, name: &str, def: &KindDef, values: &mut Values, cur: Option<&Row>) -> Result<Vec<Refusal>, String> {
    let (Some(run), Some(node), Some(anew)) = (def.field("from_backup"), def.field("from_node"), def.field("replacements")) else { return Ok(Vec::new()) };
    let refused = |code, field: &str, why: String| Ok(vec![(code, field.to_owned(), why)]);
    let said = |values: &Values, f: &SubField| values.get(&f.id).filter(|(v, dflt)| !dflt && *v != Value::Absent).map(|(v, _)| v.clone());
    let Some(cur) = cur else {
        if said(values, node).is_some() {
            return refused(RECORDED, "from_node", "the node that a volume is made on from a backup is recorded, never written: leave this field out".into());
        }
        let Some(Value::Str(from)) = said(values, run) else { return Ok(Vec::new()) };
        if string(def, values, "backup") != "on" {
            return refused("P0525", "backup", "only a volume that is backed up is made from a backup: write backup: on, and change it once the volume is made".into());
        }
        let size = if let Some((Value::Int(n), _)) = def.field("size").and_then(|f| values.get(&f.id)) { *n } else { 0 };
        return match made_on(c, tenant, (name, size), &from)? {
            Ok(on) => {
                values.insert(node.id, (Value::Str(on), false));
                Ok(Vec::new())
            }
            Err((code, why)) => refused(code, "from_backup", why),
        };
    };
    let raised = matches!((values.get(&anew.id), number(def, cur, "replacements")), (Some((Value::Int(now), _)), was) if *now > was);
    for f in [run, node] {
        let had = def.read(f, cur.fields.get(&f.id));
        if !raised && said(values, f).is_some_and(|v| v != had) {
            return refused(codes::RANGE, &f.name, "what a volume is made from is given when it is made. `nextgen volume restore` puts another volume in its place, from the backups of a time".into());
        }
        // One that is given up for lost begins empty: it comes from nothing any more.
        let value = if raised { f.default.clone().unwrap_or(Value::Absent) } else { had };
        if raised || !matches!(&value, Value::Absent) && value != Value::Str(String::new()) {
            let filled = raised && value != Value::Absent;
            values.insert(f.id, (value, filled));
        }
    }
    Ok(Vec::new())
}

/// The node, by its identity, of the run that a volume of this name and size is made from.
fn made_on(c: &Catalog<'_>, tenant: Id, (name, size): (&str, i64), from: &str) -> Result<Result<String, (&'static str, String)>, String> {
    let no = |why: String| Ok(Err((codes::RANGE, why)));
    let runs = c.kind_row(c.root, "backup_run")?.ok_or("there is no kind backup_run")?;
    let Some(run) = c.find(tenant, runs.id, from)? else { return no(format!("there is no run of backups {from} in this tenant: `nextgen backup list` prints them")) };
    let def = c.kind_of(&run)?.1;
    let members = def.field("members").map(|f| display(&f.ty, &def.read(f, run.fields.get(&f.id)))).unwrap_or_default();
    let Some(member) = members.as_array().into_iter().flatten().find(|m| m["name"] == name) else { return no(format!("the run {from} has no volume {name}")) };
    if member["ended"] != "good" || member["backup"].as_str().is_none_or(str::is_empty) {
        return no(format!("the run {from} has no good backup of volume {name}"));
    }
    if let Some(bytes) = member["bytes"].as_i64().filter(|bytes| *bytes > size) {
        return no(format!("the run {from} has {bytes} bytes of volume {name}, and the volume is declared with {size}"));
    }
    let targets = c.kind_row(c.root, "backup_target")?.ok_or("there is no kind backup_target")?;
    let Some(target) = c.find(c.root, targets.id, "default")? else { return Ok(Err((NO_TARGET, "the cluster has no backup target, where the backup is".to_owned()))) };
    if number(&c.kind_of(&target)?.1, &target, "replacements") != number(&def, &run, "target_no") {
        return no(format!("the run {from} is at a backup target that was replaced since"));
    }
    Ok(Ok(text(&def, &run, "node_id")))
}

/// Whether the node of a volume's row says that it has the data.
fn there(cx: &Ctx<'_, '_>, places: &Row, volume: Id) -> Result<bool, String> {
    let def = cx.c.def(places)?;
    Ok(about(cx, volume, places.id)?.first().is_some_and(|row| text(&def, row, "contents") == "existing"))
}

pub(crate) fn judge(cx: &mut Ctx<'_, '_>, items: &[Item], sight: &Sight) -> Result<(), String> {
    let kind = |name: &str| cx.c.kind_row(cx.c.root, name);
    let (Some(volume), Some(places), Some(workload)) = (kind("volume")?, kind("volume_node")?, kind("workload")?) else { return Ok(()) };
    // By the node, what is made there from runs: its size, and the names.
    let mut new: BTreeMap<String, (i64, Vec<&str>)> = BTreeMap::new();
    for it in items.iter().filter(|it| it.krow.id == volume.id) {
        let Action::Insert { values } = &it.action else { continue };
        let (from, node) = (string(&it.def, values, "from_backup"), string(&it.def, values, "from_node"));
        if node.is_empty() {
            continue;
        }
        if !has_target(cx, items)? {
            cx.reject(NO_TARGET, "volume", &it.name, Some("from_backup"), "this change deletes the backup target, where its backup is".into());
        }
        let size = if let Some((Value::Int(n), _)) = it.def.field("size").and_then(|f| values.get(&f.id)) { *n } else { 0 };
        let of = new.entry(node).or_default();
        of.0 = of.0.saturating_add(size);
        of.1.push(&it.name);
        // The one that it takes the place of, if this one comes from another run than that does.
        for was in items.iter().filter(|was| was.krow.id == volume.id && was.name == it.name) {
            let Some(row) = (if let Action::Delete { cur } = &was.action { cx.c.get(cur.id)? } else { None }) else { continue };
            // An empty one that is asked for in the place of a restore comes from none.
            let (before, comes) = (text(&it.def, &row, "from_backup"), !text(&it.def, &row, "from_node").is_empty());
            if comes && before != from && !there(cx, &places, row.id)? {
                let msg = format!("it is being made from the run {before}, and no other restore of it begins before that is over: wait for it, or give up what it held with `nextgen volume replace {} --empty`", it.name);
                cx.reject(GOES_ON, "volume", &it.name, None, msg);
            }
        }
    }
    for (node, (bytes, names)) in new {
        if let Err(why) = can_make(cx, &node, bytes, sight)? {
            for name in names {
                cx.reject(NOT_THERE, "volume", name, Some("from_backup"), why.clone());
            }
        }
    }
    holds(cx, items, &volume, &places, &workload)
}

/// Whether a node can make volumes of so many bytes from backups, beside all that it has.
fn can_make(cx: &Ctx<'_, '_>, node: &str, bytes: i64, sight: &Sight) -> Result<Result<(), String>, String> {
    let c = cx.c;
    let Some(node) = parse_id(node).map(|id| c.get(id)).transpose()?.flatten().filter(|n| n.state == State::Live) else {
        return Ok(Err("the node that its backup was made on was removed, and in this release a volume is made from a backup on that node alone".into()));
    };
    let facts = c.kind_row(c.root, "node_facts")?.map(|k| c.find(c.root, k.id, &node.name)).transpose()?.flatten();
    let does = facts.map(|f| Ok::<_, String>(c.kind_of(&f)?.1).map(|def| def.field("delivers").map(|d| display(&d.ty, &def.read(d, f.fields.get(&d.id)))))).transpose()?.flatten();
    if !does.is_some_and(|d| d.as_array().into_iter().flatten().any(|d| d == "restores")) {
        return Ok(Err(format!("the release of node {} makes no volume from a backup: raise that node first", node.name)));
    }
    let left = volumes_left(c, &node)?.unwrap_or(0);
    if bytes <= left {
        return Ok(Ok(()));
    }
    // What a node has free is told to who reads the root alone (ADR 0022).
    let figures = if sight.sees(c, c.root)? { format!(": {bytes} bytes are asked, and its volume group may be given {left}") } else { String::new() };
    Ok(Err(format!("node {} has no room for it beside what is there, which is set aside and not removed{figures}", node.name)))
}

/// Judges what the changeset does to holds.
fn holds(cx: &mut Ctx<'_, '_>, items: &[Item], volume: &Row, places: &Row, workload: &Row) -> Result<(), String> {
    let mut making: Option<Vec<String>> = None;
    for it in items.iter().filter(|it| it.krow.id == workload.id) {
        let (Action::Insert { values } | Action::Update { values, .. }) = &it.action else { continue };
        let Some(hold) = it.def.field("hold") else { continue };
        let stands = if let Action::Update { old, .. } = &it.action { old.get(&hold.id) == Some(&Value::Str("recovering".into())) } else { false };
        let Some((now, left_out)) = values.get(&hold.id) else { continue };
        if *now == Value::Str("recovering".into()) {
            continue;
        }
        if stands && *left_out {
            cx.reject(HOLD_LEFT_OUT, "workload", &it.name, Some("hold"), "it is held, and this change does not say what becomes of that: write hold: recovering to keep it stopped, or hold: none to let it start".into());
            continue;
        }
        let mounts = it.def.field("mounts").and_then(|f| Some(display(&f.ty, &values.get(&f.id)?.0))).unwrap_or_default();
        let mounts: Vec<&str> = mounts.as_array().into_iter().flatten().filter_map(|m| m["volume"].as_str()).collect();
        if !stands && mounts.is_empty() {
            continue;
        }
        if making.is_none() {
            making = Some(being_made(cx, items, volume, places)?);
        }
        let of: Vec<&str> = making.iter().flatten().map(String::as_str).filter(|name| stands || mounts.contains(name)).collect();
        if !of.is_empty() {
            let msg = format!("volumes of this tenant are being made from backups, and none of its workloads that are held or mount one starts before they are whole: {}", of.join(", "));
            cx.reject(NOT_WHOLE, "workload", &it.name, Some("hold"), msg);
        }
    }
    Ok(())
}

/// The volumes of the tenant that are being made from a run once this changeset is applied, by name.
fn being_made(cx: &Ctx<'_, '_>, items: &[Item], volume: &Row, places: &Row) -> Result<Vec<String>, String> {
    let mut from = Vec::new();
    each(cx.c, cx.tenant, volume.id, |row| {
        let def = cx.c.kind_of(&row)?.1;
        if !text(&def, &row, "from_node").is_empty() {
            from.push((row.id, row.name));
        }
        Ok(true)
    })?;
    let mut out = Vec::new();
    for (id, name) in from {
        let now = items.iter().find(|it| it.id == id).map(|it| &it.action);
        let stays = match now {
            Some(Action::Delete { .. }) => false,
            Some(Action::Insert { .. } | Action::Update { .. } | Action::Unchanged) | None => true,
        };
        if stays && !there(cx, places, id)? {
            out.push(name);
        }
    }
    let made = items.iter().filter(|it| it.krow.id == volume.id).filter(|it| if let Action::Insert { values } = &it.action { !string(&it.def, values, "from_node").is_empty() } else { false });
    out.extend(made.map(|it| it.name.clone()));
    out.sort();
    Ok(out)
}
