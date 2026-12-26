//! What a changeset may do to a volume that is on a node, and what its plan says of the data and of
//! its backups (ADR 0006). Admission sees the store alone: whether the data is there, or was lost, is
//! in the row that says where the volume is, as its controller wrote it from what the node said.

use crate::eval::{Action, Ctx, Item, Values, below, each, listed};
use ng_authz::{Catalog, Sight, id_text};
use ng_decide::backups::{MOST, Workload, together};
use ng_kinds::{Effect, KindDef, Value, codes, display};
use ng_model::{FieldId, Id, Page, Row, State};
use std::collections::{BTreeMap, BTreeSet};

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
/// More volumes belong together than one run holds.
const TOO_MANY: &str = "W0306";
/// Volumes that were backed up apart are backed up together, and some of them more often.
const JOINED: &str = "W0307";

/// A cluster has one backup target, of this name.
const TARGET: &str = "default";
const NOT_DEFAULT: &str = "R0902";
const NOT_HTTPS: &str = "R0903";
const BACKED_UP: &str = "R0904";
/// The most names that one message has.
const NAMED: usize = 10;

/// How long a deleted volume's data is kept (`ng_decide::times`).
const KEPT: &str = "7 days";

/// Where a volume is, by the row its controller wrote.
struct Place {
    node: String,
    state: String,
    replacement: i64,
}

/// A field as a person reads it. One that has no value is empty.
pub(crate) fn text(def: &KindDef, row: &Row, field: &str) -> String {
    let value = def.field(field).map(|f| display(&f.ty, &def.read(f, row.fields.get(&f.id)))).filter(|v| !v.is_null());
    value.map(|v| v.as_str().map_or_else(|| v.to_string(), str::to_owned)).unwrap_or_default()
}

/// The live rows of a kind about an object.
pub(crate) fn about(c: &Catalog<'_>, object: Id, kind: Id) -> Result<Vec<Row>, String> {
    let (mut out, mut after) = (Vec::new(), None);
    loop {
        let p = c.reader().about(object, Page { after: after.take(), limit: 0 }).map_err(|e| format!("the store's read failed: {e:?}"))?;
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
    let mut all: Option<Vec<Row>> = None;
    for it in items.iter().filter(|it| it.krow.id == volume.id) {
        let shown = |values: &Values, field: &str| it.def.field(field).and_then(|f| Some(display(&f.ty, &values.get(&f.id)?.0))).and_then(|v| v.as_str().map(str::to_owned)).unwrap_or_default();
        let (Action::Insert { values } | Action::Update { values, .. }) = &it.action else {
            if let Action::Delete { cur } = &it.action
                && let Some(row) = about(cx.c, cur.id, places.id)?.first()
            {
                let at = place(row);
                // One that was being made from a backup holds nothing of anyone's, and is removed. One that
                // was to become of a copy holds what that did.
                if !text(&it.def, cur, "from_backup").is_empty() && text(&def, row, "contents") != "existing" {
                    continue;
                }
                if items.iter().any(|by| by.krow.id == volume.id && by.name == it.name && matches!(by.action, Action::Insert { .. })) {
                    let msg = format!(
                        "node {} sets aside what it holds now, and `nextgen volume restore {} --undo` puts that back for as long as the node keeps it. The node removes it {KEPT} later, or sooner while its volume group has under a tenth free, but not within a day, and not before all that is being restored is there. Until then its size is not free there",
                        at.node, it.name
                    );
                    cx.warn(ASIDE, "volume", &it.name, None, msg);
                    continue;
                }
                // What a node has free is told to who reads the root alone (ADR 0022).
                let now = if sight.sees(cx.c, cx.c.root)? { scarce(cx, &at.node)? } else { None };
                let now = match now {
                    Some(true) => ". It has under a tenth free now, so this one goes as soon as its turn comes",
                    Some(false) => ". It has more than that free now",
                    None => "",
                };
                let msg = format!(
                    "node {} sets aside what it holds, and a volume of this name and size that is declared with from_copy: {} has that again, for as long as the node keeps it. The node removes it {KEPT} later, or sooner while its volume group has under a tenth free, what was set aside first before the rest{now}. Until then its size is not free there",
                    at.node,
                    id_text(cur.id)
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
        if newly && shown(values, "backup") == "on" && !has_target(cx, items)? {
            let msg = "nothing backs it up: the cluster has no backup target. Keep a copy elsewhere of what must not be lost, or write backup: off to say that you know";
            cx.warn(NO_BACKUP, "volume", &it.name, Some("backup"), msg.into());
        }
        let Action::Update { cur, old, changed, .. } = &it.action else {
            if all.is_none() {
                all = Some(listed(cx.c, cx.tenant, places.id)?);
            }
            let of_name = || all.iter().flatten().filter(|r| text(&def, r, "volume") == it.name);
            if let Some(row) = of_name().next()
                && shown(values, "from_node").is_empty()
            {
                // The one that was deleted last, of those that a volume can become of.
                let mut newest = None;
                for id in of_name().filter(|r| text(&def, r, "state") == "aside").filter_map(|r| r.target) {
                    newest = newest.max(cx.c.get(id)?.map(|was| (was.index, id)));
                }
                let way = newest.map(|(_, id)| format!(". With from_copy: {} it has that", id_text(id))).unwrap_or_default();
                cx.warn(EMPTY, "volume", &it.name, None, format!("a volume of this name was deleted, and what it held is still on node {}: that does not come along, and this one starts empty{way}", place(row).node));
            }
            continue;
        };
        let at = about(cx.c, cur.id, places.id)?.first().map(place);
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
        if mounted && starts && !about(cx.c, cur.id, instance.id)?.is_empty() {
            let ms = int(values, it.def.field("stop_grace").map(|f| f.id));
            let grace = if ms % 1000 == 0 { format!("{} s", ms / 1000) } else { format!("{ms} ms") };
            let msg = format!("it mounts a volume, which one instance has at a time: the one that runs is stopped first, for which it has {grace}, and nothing answers from then until the next one is ready");
            cx.warn(GAP, "workload", &it.name, None, msg);
        }
    }
    target(cx, items, volume.id)?;
    sets(cx, items, &volume, &workload)
}

// ---- Backups. ----

/// Whether the cluster has a backup target once this changeset is applied.
pub(crate) fn has_target(cx: &Ctx<'_, '_>, items: &[Item]) -> Result<bool, String> {
    let Some(kind) = cx.c.kind_row(cx.c.root, "backup_target")? else { return Ok(false) };
    match items.iter().find(|it| it.krow.id == kind.id && it.name == TARGET).map(|it| &it.action) {
        Some(Action::Delete { .. }) => Ok(false),
        Some(Action::Insert { .. } | Action::Update { .. } | Action::Unchanged) => Ok(true),
        None => Ok(cx.c.find(cx.c.root, kind.id, TARGET)?.is_some()),
    }
}

/// What is wrong with a target's address, by the rule of the node protocol for one.
fn address_fault(address: &str) -> Option<(&'static str, String)> {
    let Some(rest) = address.strip_prefix("https://") else {
        return Some((NOT_HTTPS, format!("{address} is not an https address, and backups and their login go only over TLS")));
    };
    let host = rest.split('/').next().unwrap_or_default();
    let plain = address.bytes().all(|b| b.is_ascii_graphic() && !matches!(b, b'#' | b'\\' | b'?'));
    (!plain || host.is_empty() || host.contains('@')).then(|| (codes::RANGE, "a target's address is https://HOST[:PORT][/PATH], with no login in it: that is in the secret that credential names".to_owned()))
}

/// Judges the backup target.
fn target(cx: &mut Ctx<'_, '_>, items: &[Item], volume: Id) -> Result<(), String> {
    let Some(kind) = cx.c.kind_row(cx.c.root, "backup_target")? else { return Ok(()) };
    for it in items.iter().filter(|it| it.krow.id == kind.id) {
        match &it.action {
            Action::Insert { values } | Action::Update { values, .. } => {
                if it.name != TARGET {
                    cx.reject(NOT_DEFAULT, "backup_target", &it.name, None, format!("a cluster has one backup target in this release, named {TARGET}"));
                }
                let said = |field: &str| if let Some((Value::Str(s), _)) = it.def.field(field).and_then(|f| values.get(&f.id)) { s.as_str() } else { "" };
                if let Some((code, why)) = address_fault(said("address")) {
                    cx.reject(code, "backup_target", &it.name, Some("address"), why);
                }
                if !said("ca").is_empty() && !said("ca").contains("-----BEGIN CERTIFICATE-----") {
                    cx.reject(codes::RANGE, "backup_target", &it.name, Some("ca"), "it is no certificate in PEM, which begins with -----BEGIN CERTIFICATE-----".into());
                }
            }
            Action::Delete { .. } if it.name == TARGET => {
                let (count, names) = backed_up(cx, items, volume)?;
                if count > 0 {
                    let more = if count > names.len() { " and others" } else { "" };
                    cx.reject(BACKED_UP, "backup_target", &it.name, None, format!("{count} volumes are backed up to it: {}{more}. Set backup: off on each first", names.join(", ")));
                }
            }
            Action::Delete { .. } | Action::Unchanged => {}
        }
    }
    Ok(())
}

/// How many volumes of the cluster declare that they are backed up, once this changeset is applied, and
/// the first few by their tenant's path and name.
fn backed_up(cx: &Ctx<'_, '_>, items: &[Item], volume: Id) -> Result<(usize, Vec<String>), String> {
    let (mut count, mut names) = (0, Vec::new());
    for t in [cx.c.root].into_iter().chain(below(cx.c, cx.c.root)?) {
        let mut on = BTreeSet::new();
        each(cx.c, t, volume, |row| {
            let def = cx.c.kind_of(&row)?.1;
            if text(&def, &row, "backup") == "on" {
                on.insert(row.name);
            }
            Ok(true)
        })?;
        for it in items.iter().filter(|it| t == cx.tenant && it.krow.id == volume) {
            match &it.action {
                Action::Insert { values } | Action::Update { values, .. } if word(it, values, "backup") == "on" => {
                    on.insert(it.name.clone());
                }
                Action::Unchanged => {}
                Action::Insert { .. } | Action::Update { .. } | Action::Delete { .. } => {
                    on.remove(&it.name);
                }
            }
        }
        count += on.len();
        if !on.is_empty() && names.len() < NAMED {
            let path = cx.c.tenant_path(t)?;
            names.extend(on.iter().take(NAMED - names.len()).map(|name| format!("{path}/{name}")));
        }
    }
    Ok((count, names))
}

fn word<'v>(it: &Item, values: &'v Values, field: &str) -> &'v str {
    let value = it.def.field(field).and_then(|f| values.get(&f.id));
    if let Some((Value::Str(s), _)) = value { s } else { "" }
}

/// What a tenant's workloads call and mount, by name, and how often each of its volumes that is backed
/// up is.
#[derive(Clone, Default)]
struct Links {
    workloads: BTreeMap<String, [Vec<String>; 2]>,
    periods: BTreeMap<String, i64>,
}

impl Links {
    /// The volumes that are backed up together with those that a workload mounts, or that are mounted by
    /// what it calls or is called by.
    fn with(&self, workload: &str) -> BTreeSet<&str> {
        let volumes: BTreeSet<&str> = self.workloads.values().flat_map(|[_, mounts]| mounts).map(String::as_str).collect();
        let volumes: Vec<&str> = volumes.into_iter().collect();
        let names: Vec<&String> = self.workloads.keys().collect();
        let place = |name: &String| names.binary_search(&name).ok();
        let mut all: Vec<Workload> = self.workloads.values().map(|[calls, mounts]| Workload { calls: calls.iter().filter_map(place).collect(), mounts: mounts.iter().filter_map(|m| volumes.binary_search(&m.as_str()).ok()).collect() }).collect();
        // From a volume that this one workload mounts, which is not there.
        let from = volumes.len();
        if let Some(w) = names.binary_search(&&workload.to_owned()).ok().and_then(|n| all.get_mut(n)) {
            w.mounts.push(from);
        }
        together(from, &all).volumes.into_iter().filter_map(|n| volumes.get(n).copied()).filter(|name| self.periods.contains_key(*name)).collect()
    }

    fn period(&self, of: &BTreeSet<&str>) -> Option<i64> {
        of.iter().filter_map(|name| self.periods.get(*name)).min().copied()
    }
}

/// The names that a field of references holds: in a list of them, or in a list of records.
fn names_in(shown: &serde_json::Value) -> Vec<String> {
    shown.as_array().into_iter().flatten().filter_map(|x| x.as_str().or_else(|| x["volume"].as_str())).map(str::to_owned).collect()
}

/// Says what a change of calls or mounts does to the sets that are backed up at one instant: that a set
/// is larger than one run holds, and whose volumes are backed up more often from now on.
fn sets(cx: &mut Ctx<'_, '_>, items: &[Item], volume: &Row, workload: &Row) -> Result<(), String> {
    let links = |it: &&Item| match &it.action {
        Action::Insert { .. } => true,
        Action::Update { changed, .. } => ["calls", "mounts"].iter().any(|f| it.def.field(f).is_some_and(|f| changed.contains(&f.id))),
        Action::Unchanged | Action::Delete { .. } => false,
    };
    let changed: Vec<&Item> = items.iter().filter(|it| it.krow.id == workload.id).filter(links).collect();
    if changed.is_empty() || !has_target(cx, items)? {
        return Ok(());
    }
    let mut before = Links::default();
    let period = |def: &KindDef, row: &Row| if let Some(Value::Int(n)) = def.field("backup_every").map(|f| def.read(f, row.fields.get(&f.id))) { n } else { 0 };
    each(cx.c, cx.tenant, volume.id, |row| {
        let def = cx.c.kind_of(&row)?.1;
        if text(&def, &row, "backup") == "on" {
            let every = period(&def, &row);
            before.periods.insert(row.name, every);
        }
        Ok(true)
    })?;
    each(cx.c, cx.tenant, workload.id, |row| {
        let def = cx.c.kind_of(&row)?.1;
        let of = |field: &str| def.field(field).map_or_else(Vec::new, |f| names_in(&display(&f.ty, &def.read(f, row.fields.get(&f.id)))));
        before.workloads.insert(row.name.clone(), [of("calls"), of("mounts")]);
        Ok(true)
    })?;
    let mut after = before.clone();
    for it in items {
        let values = match &it.action {
            Action::Insert { values } | Action::Update { values, .. } => Some(values),
            Action::Delete { .. } => None,
            Action::Unchanged => continue,
        };
        if it.krow.id == volume.id {
            after.periods.remove(&it.name);
            if let Some(values) = values.filter(|values| word(it, values, "backup") == "on") {
                after.periods.insert(it.name.clone(), int(values, it.def.field("backup_every").map(|f| f.id)));
            }
        } else if it.krow.id == workload.id {
            after.workloads.remove(&it.name);
            if let Some(values) = values {
                let of = |field: &str| it.def.field(field).and_then(|f| Some(names_in(&display(&f.ty, &values.get(&f.id)?.0)))).unwrap_or_default();
                after.workloads.insert(it.name.clone(), [of("calls"), of("mounts")]);
            }
        }
    }
    let mut said: Vec<BTreeSet<&str>> = Vec::new();
    for it in changed {
        let set = after.with(&it.name);
        if set.len() < 2 || said.contains(&set) {
            continue;
        }
        let was = before.with(&it.name);
        if set.len() > MOST && set.len() > was.len() {
            cx.warn(TOO_MANY, "workload", &it.name, Some("calls"), format!("{} volumes are backed up together with it, and one run holds {MOST}: they are backed up in turns, so not all of them at one instant", set.len()));
        }
        // A volume had the shortest period of the set that it was in, and that was one of these sets.
        let every = after.period(&set);
        let own = |name: &str| {
            let mounts = |w: &&String| before.workloads[*w][1].iter().any(|m| m == name);
            before.workloads.keys().find(mounts).and_then(|w| before.period(&before.with(w)))
        };
        let sooner: Vec<(&str, i64)> = set.iter().filter_map(|name| Some((*name, own(name)?))).filter(|(_, was)| every.is_some_and(|now| now < *was)).collect();
        if let (Some(every), false) = (every, sooner.is_empty()) {
            let each: Vec<String> = sooner.iter().take(NAMED).map(|(name, was)| format!("{name} (now each {})", span(*was))).collect();
            let more = if sooner.len() > NAMED { " and others" } else { "" };
            cx.warn(JOINED, "workload", &it.name, Some("calls"), format!("volumes that workloads of one set mount are backed up together, at one instant. From now on each {} these are too: {}{more}", span(every), each.join(", ")));
        }
        said.push(set);
    }
    Ok(())
}

/// A length of time in the largest unit that it is a whole number of.
fn span(ms: i64) -> String {
    let unit = [(86_400_000, "d"), (3_600_000, "h"), (60_000, "m"), (1_000, "s")].into_iter().find(|(n, _)| ms % n == 0);
    unit.map_or_else(|| format!("{ms}ms"), |(n, unit)| format!("{}{unit}", ms / n))
}
