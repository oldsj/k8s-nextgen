//! What a changeset may do while volumes come back from a run of backups, or from the copies that were
//! set aside (ADR 0006).
//!
//! **A volume is made from a run or of a copy once, and says so for as long as it is there:** which one is
//! given when it is made, and only another volume in its place comes from another. **It is being made** until
//! the store has it as there, and for so long no workload of its tenant is let go of its hold: one that
//! mounts a volume that is whole would start, and write, beside one that is not.
//!
//! **A copy becomes one volume.** It is named by the identity that it had, and is judged here, in the turn:
//! it stands, nobody has decided that it goes, and no other volume was to become of it.

use crate::decide::volumes_left;
use crate::eval::{Action, Ctx, Item, Values, each, listed};
use crate::volumes::{about, has_target, text};
use ng_authz::{Catalog, Sight, id_text, parse_id};
use ng_kinds::{KindDef, SubField, Value, codes, display};
use ng_model::{Id, Row, State};
use std::collections::BTreeMap;

/// A put says nothing of the hold that stands.
const HOLD_LEFT_OUT: &str = "P0523";
/// A hold is lifted while volumes are being made from a run or of a copy.
const NOT_WHOLE: &str = "P0530";
/// The node that has the backup's data, or the copy, cannot make the volume.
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

/// Judges what a put says that a volume is made from, and records on it the node of that run or copy, where
/// it is made. One that is there keeps them, whether the put names them or not.
pub(crate) fn origin(c: &Catalog<'_>, tenant: Id, name: &str, def: &KindDef, values: &mut Values, cur: Option<&Row>) -> Result<Vec<Refusal>, String> {
    let (Some(run), Some(copy), Some(node), Some(anew)) = (def.field("from_backup"), def.field("from_copy"), def.field("from_node"), def.field("replacements")) else { return Ok(Vec::new()) };
    let refused = |code, field: &str, why: String| Ok(vec![(code, field.to_owned(), why)]);
    let said = |values: &Values, f: &SubField| values.get(&f.id).filter(|(v, dflt)| !dflt && *v != Value::Absent).map(|(v, _)| v.clone());
    let Some(cur) = cur else {
        if said(values, node).is_some() {
            return refused(RECORDED, "from_node", "the node that a volume is made on is recorded, never written: leave this field out".into());
        }
        let size = if let Some((Value::Int(n), _)) = def.field("size").and_then(|f| values.get(&f.id)) { *n } else { 0 };
        let (field, on) = match (said(values, run), said(values, copy)) {
            (Some(Value::Str(from)), None) => {
                if string(def, values, "backup") != "on" {
                    return refused("P0525", "backup", "only a volume that is backed up is made from a backup: write backup: on, and change it once the volume is made".into());
                }
                (run, made_on(c, tenant, (name, size), &from)?)
            }
            (None, Some(Value::Str(from))) => (copy, kept_on(c, tenant, (name, size), &from)?.map_err(|why| (codes::RANGE, why))),
            (Some(_), Some(_)) => return refused(codes::RANGE, "from_copy", "a volume is made from a backup or of a copy, and not from both".into()),
            _ => return Ok(Vec::new()),
        };
        return match on {
            Ok(on) => {
                values.insert(node.id, (Value::Str(on), false));
                Ok(Vec::new())
            }
            Err((code, why)) => refused(code, &field.name, why),
        };
    };
    let raised = matches!((values.get(&anew.id), number(def, cur, "replacements")), (Some((Value::Int(now), _)), was) if *now > was);
    for f in [run, copy, node] {
        let had = def.read(f, cur.fields.get(&f.id));
        if !raised && said(values, f).is_some_and(|v| v != had) {
            return refused(codes::RANGE, &f.name, "what a volume is made from is given when it is made. `nextgen volume restore` puts another volume in its place, from the backups of a time, and with --undo the one that was there before".into());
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

/// The node, by its identity, that has the copy which a volume of this name and size is to become of. An
/// identity that is another tenant's is told of as one that nobody has.
fn kept_on(c: &Catalog<'_>, tenant: Id, (name, size): (&str, i64), from: &str) -> Result<Result<String, String>, String> {
    let of_root = |kind: &str| c.kind_row(c.root, kind)?.ok_or_else(|| format!("there is no kind {kind}"));
    let (volumes, places) = (of_root("volume")?, of_root("volume_node")?);
    let was = parse_id(from).filter(|id| id_text(*id) == from).map(|id| c.get(id)).transpose()?.flatten();
    let Some(was) = was.filter(|was| was.kind == volumes.id && was.tenant == tenant && was.name == name && was.state != State::Live) else {
        return Ok(Err(format!("no volume {name} of this tenant that was deleted had the identity {from}")));
    };
    let def = c.def(&places)?;
    let row = about(c, was.id, places.id)?.into_iter().next();
    let node = def.field("node").map(|f| f.id);
    let on = row.as_ref().map(|row| c.reader().refs_from(row.id).map_err(|e| format!("the store's read failed: {e:?}"))).transpose()?;
    let on = on.into_iter().flatten().find(|r| Some(r.field) == node).and_then(|r| r.r.target);
    let (Some(row), Some(on)) = (row, on) else { return Ok(Err(format!("nothing is kept any more of the volume {name} that had the identity {from}"))) };
    match text(&def, &row, "state").as_str() {
        "aside" => {}
        "removing" => return Ok(Err(format!("the time of the copy {from} is over, and its node was told to remove it"))),
        _ => return Ok(Err(format!("its node has not said yet that it has set the copy {from} aside: ask again in a moment"))),
    }
    let had = number(&c.kind_of(&was)?.1, &was, "size");
    if had != size {
        return Ok(Err(format!("the copy {from} has {had} bytes, and the volume is declared with {size}: nothing is copied, so it has the size that the copy has")));
    }
    if becomes(c, &was, &volumes, &places)? {
        return Ok(Err(format!("another volume {name} was made of the copy {from}, or is to be")));
    }
    Ok(Ok(id_text(on)))
}

/// Whether a volume that is there, or that a node may have something of still, was to become of this copy.
fn becomes(c: &Catalog<'_>, copy: &Row, volumes: &Row, places: &Row) -> Result<bool, String> {
    let mut all = listed(c, copy.tenant, volumes.id)?;
    for id in listed(c, copy.tenant, places.id)?.into_iter().filter_map(|row| row.target) {
        all.extend(c.get(id)?.filter(|v| v.state != State::Live));
    }
    let of = id_text(copy.id);
    Ok(all.iter().map(|v| Ok(text(&c.kind_of(v)?.1, v, "from_copy") == of)).collect::<Result<Vec<_>, String>>()?.contains(&true))
}

/// Whether the node of a volume's row says that it has the data.
fn there(cx: &Ctx<'_, '_>, places: &Row, volume: Id) -> Result<bool, String> {
    let def = cx.c.def(places)?;
    Ok(about(cx.c, volume, places.id)?.first().is_some_and(|row| text(&def, row, "contents") == "existing"))
}

pub(crate) fn judge(cx: &mut Ctx<'_, '_>, items: &[Item], sight: &Sight) -> Result<(), String> {
    let kind = |name: &str| cx.c.kind_row(cx.c.root, name);
    let (Some(volume), Some(places), Some(workload)) = (kind("volume")?, kind("volume_node")?, kind("workload")?) else { return Ok(()) };
    // By the node, what is made there from runs and of copies: the room that it asks, and each name with
    // the field that says where it comes from.
    let mut new: BTreeMap<String, (i64, Vec<_>)> = BTreeMap::new();
    for it in items.iter().filter(|it| it.krow.id == volume.id) {
        let Action::Insert { values } = &it.action else { continue };
        let (from, node) = (string(&it.def, values, "from_backup"), string(&it.def, values, "from_node"));
        if node.is_empty() {
            continue;
        }
        let is_copy = from.is_empty();
        if !is_copy && !has_target(cx, items)? {
            cx.reject(NO_TARGET, "volume", &it.name, Some("from_backup"), "this change deletes the backup target, where its backup is".into());
        }
        let size = if let Some((Value::Int(n), _)) = it.def.field("size").and_then(|f| values.get(&f.id)) { *n } else { 0 };
        let of = new.entry(node).or_default();
        // A copy has its room already.
        of.0 = of.0.saturating_add(if is_copy { 0 } else { size });
        of.1.push((&it.name, if is_copy { "from_copy" } else { "from_backup" }));
        // The one that it takes the place of, if this one comes from elsewhere than that does.
        for was in items.iter().filter(|was| was.krow.id == volume.id && was.name == it.name) {
            let Some(row) = (if let Action::Delete { cur } = &was.action { cx.c.get(cur.id)? } else { None }) else { continue };
            // An empty one that is asked for in the place of a restore comes from none.
            let (run, copy) = (text(&it.def, &row, "from_backup"), text(&it.def, &row, "from_copy"));
            // A restore from a run is given up for the copies that it replaced: what is made of it holds
            // nothing of anyone's. What is becoming of a copy is the data itself.
            let (before, goes_on) = if copy.is_empty() { (format!("from the run {run}"), !run.is_empty() && !is_copy && run != from) } else { (format!("of the copy {copy}"), true) };
            if goes_on && !there(cx, &places, row.id)? {
                let msg = format!("it is being made {before}, and no other restore of it begins before that is over: wait for it, or give that up with `nextgen volume replace {} --empty`", it.name);
                cx.reject(GOES_ON, "volume", &it.name, None, msg);
            }
        }
    }
    for (node, (bytes, names)) in new {
        if let Err(why) = can_make(cx, &node, bytes, sight)? {
            for (name, field) in names {
                cx.reject(NOT_THERE, "volume", name, Some(field), why.clone());
            }
        }
    }
    holds(cx, items, &volume, &places, &workload)
}

/// Whether a node can make volumes of so many bytes from backups, or of copies, beside all that it has.
fn can_make(cx: &Ctx<'_, '_>, node: &str, bytes: i64, sight: &Sight) -> Result<Result<(), String>, String> {
    let c = cx.c;
    let Some(node) = parse_id(node).map(|id| c.get(id)).transpose()?.flatten().filter(|n| n.state == State::Live) else {
        return Ok(Err("the node that its backup was made on, or that has the copy, was removed, and in this release a volume is made from either on that node alone".into()));
    };
    let facts = c.kind_row(c.root, "node_facts")?.map(|k| c.find(c.root, k.id, &node.name)).transpose()?.flatten();
    let does = facts.map(|f| Ok::<_, String>(c.kind_of(&f)?.1).map(|def| def.field("delivers").map(|d| display(&d.ty, &def.read(d, f.fields.get(&d.id)))))).transpose()?.flatten();
    if !does.is_some_and(|d| d.as_array().into_iter().flatten().any(|d| d == "restores")) {
        return Ok(Err(format!("the release of node {} makes no volume from a backup or of a copy: raise that node first", node.name)));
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
            let msg = format!("volumes of this tenant are being made from backups or of copies, and none of its workloads that are held or mount one starts before they are whole: {}", of.join(", "));
            cx.reject(NOT_WHOLE, "workload", &it.name, Some("hold"), msg);
        }
    }
    Ok(())
}

/// The volumes of the tenant that are being made from a run or of a copy once this changeset is applied, by
/// name.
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
