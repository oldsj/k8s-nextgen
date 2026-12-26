//! controller:backups: one run for all volumes of a set, ordered when the first of them is due (ADR
//! 0006).
//!
//! **A run is ordered and ended by one volume, for all of it.** Each has a row of its own, made in its
//! own turn, and a run updates those of all its members in the entry that writes the run. Two volumes
//! that are due at once both update from what they read, so the second is refused and finds the run.
//!
//! **What a run holds is what its record names, by identity.** The set is worked out at the order alone.
//!
//! The record of a run is found by its name, which the members' rows have: there are thousands of old
//! ones about a volume, and no decision reads them all but one for an ask.

use crate::diagnoses::holds;
use crate::{Answer, BackupAsk, Clock, Controller, Decision, DecisionRow, Look, NodeState, Now, Seen, Until, View, id_text, parse_id};
use ng_admission::{rev_text, time};
use ng_decide::backups::{self, Candidate, Comes, Data, Ended, Flight, Runs, Said, Together, Why, Workload, left_out};
use ng_model::{Hash, Id, Read};
use ng_nodeproto::v1::{BackupEnd, BackupPhase, Delivers, MAX_MEMBERS, Part, Reason};
use serde_json::{Map, Value as Json, json};
use std::collections::{BTreeMap, BTreeSet};

pub(crate) struct Backups;

const _: () = assert!(backups::MOST == MAX_MEMBERS);

/// The most objects that an order names as read: the store takes 1000, and the run and what it needs
/// come first.
const READS: usize = 900;
/// The most volumes that a record names as left out. A set may be of any size, and a record is kept.
const NAMED: usize = 64;
const DUE: &str = "R0307";
const GONE: &str = "R0308";

/// A backup that is at the target.
#[derive(Clone, Debug, PartialEq, Eq)]
struct Good {
    backup: Hash,
    bytes: i64,
    sent: i64,
    read: Option<String>,
}

impl Controller for Backups {
    fn name(&self) -> &'static str {
        "backups"
    }

    fn decide(&self, v: &View<'_>, now: Now) -> Answer {
        let o = v.object();
        let row = v.its("volume_backup").next();
        let target = v.all("backup_target").iter().find(|t| t.live());
        if let Some(row) = row.filter(|r| !r.text("run").is_empty()) {
            return flight(v, now, row, target);
        }
        if !o.live() {
            let rows = row.into_iter().cloned().chain(diagnosis(v, DUE)).chain(diagnosis(v, GONE));
            let rows: Vec<DecisionRow> = rows.map(|r| DecisionRow::End { id: r.id, prev: r.rev }).collect();
            return if rows.is_empty() { nothing("the volume is deleted") } else { writes(v, "the volume is deleted: its backups stay at the target", Vec::new(), rows) };
        }
        let on = o.text("backup") == "on";
        let (Some(target), true) = (target, on) else {
            let why = if on { "there is no backup target" } else { "the volume declares backup: off" };
            return lifted(v, why).unwrap_or_else(|| nothing(why));
        };
        let no = target.int("replacements");
        let Some(row) = row else {
            if data(v.its("volume_node").next(), true) == Data::NotMade {
                return nothing("the volume is not made yet");
            }
            let mut fields = json!({"volume": o.name, "newest_ms": now.running, "newest_no": no});
            // What it was made from is its newest backup, so that a target that lost everything since is not
            // begun anew in silence. One that became of a copy goes on with the backups of its name.
            let from = match (o.text("from_backup"), o.text("from_copy")) {
                ("", "") => None,
                ("", _) => v.newest_of(&o.name, no),
                (from, _) => v.named("backup_run", from),
            };
            if let Some((run, m)) = from.as_ref().filter(|run| run.int("target_no") == no).and_then(|run| Some((run, of_name(run, &o.name)?))) {
                more(&mut fields, json!({"newest": run.name, "newest_at": run.value("instant"), "newest_bytes": m["bytes"]}));
            }
            let fields = object(fields);
            let row = DecisionRow::Insert { id: v.fresh(0), kind: "volume_backup".into(), name: o.name.clone(), about: None, fields };
            return writes(v, &format!("volume {} is backed up from now on", o.name), vec![read(target)], vec![row]);
        };
        if let Some(answer) = renumbered(v, now, row, target) {
            return answer;
        }
        let runs = runs(o, row);
        if let Some(answer) = problems(v, now, row, &runs) {
            return answer;
        }
        let late = backups::late(&runs, v.times());
        let rest = |until: Vec<Until>, why: String| waits(now, until.into_iter().chain([time_of(late)]).collect(), why);
        let (due, asks) = (backups::due(&runs, v.times()), v.asks());
        // An ask is met once: a run that names it may be older than this control plane.
        let met = |a: &&&BackupAsk| v.all("backup_run").iter().any(|r| r.text("ask") == id_text(a.id));
        let ask = asks.iter().find(|a| !met(a)).copied();
        if ask.is_none() && due > now.running {
            return rest(vec![time_of(due)], format!("the next run of volume {} is not due yet", o.name));
        }
        match order(v, now, target, ask) {
            Ok(order) => Answer::Write(order),
            Err((until, why)) => rest(until, why),
        }
    }
}

// ---- What comes before a run. ----

/// The row speaks of the target as it was when this was its number. A number that was raised says that
/// the target is a new one, which has none of the backups before.
fn renumbered(v: &View<'_>, now: Now, row: &Seen, target: &Seen) -> Option<Answer> {
    let (no, was) = (target.int("replacements"), row.int("newest_no"));
    let name = &v.object().name;
    // A lower one is another object's under the same name, and says nothing of what is there.
    let (fields, why) = match no.cmp(&was) {
        std::cmp::Ordering::Equal => return None,
        std::cmp::Ordering::Less => (json!({"newest_no": no}), format!("the backup target was declared again; volume {name} goes on there")),
        std::cmp::Ordering::Greater => (
            json!({"newest_no": no, "newest": "", "newest_at": 0, "newest_ms": now.running, "newest_bytes": 0, "last_ms": 0, "failures": 0, "read_part": "", "read_ms": 0}),
            format!("the backup target was replaced: volume {name} has no backup there"),
        ),
    };
    Some(writes(v, &why, vec![read(target)], vec![update(row, fields)]))
}

fn runs(o: &Seen, row: &Seen) -> Runs {
    Runs { period: o.int("backup_every"), last_ms: row.int("last_ms"), ended_ms: row.int("ended_ms"), failures: row.int("failures"), newest_ms: row.int("newest_ms") }
}

/// The row of a problem of the object. Another volume may have had the name before.
fn diagnosis(v: &View<'_>, code: &str) -> Option<Seen> {
    v.named("diagnosis", &format!("{}/{}", v.object().name, code.to_lowercase())).filter(|d| d.target == Some(v.object().id))
}

/// Ends the problems of a volume that is not to be backed up.
fn lifted(v: &View<'_>, why: &str) -> Option<Answer> {
    let rows: Vec<DecisionRow> = [DUE, GONE].iter().filter_map(|code| says(v, code, None)).collect();
    (!rows.is_empty()).then(|| writes(v, &format!("volume {} is not backed up: {why}", v.object().name), Vec::new(), rows))
}

/// The row by which a problem comes to be open with these facts, or ended. None: it is so already.
fn says(v: &View<'_>, code: &str, facts: Option<Json>) -> Option<DecisionRow> {
    let (o, row) = (v.object(), diagnosis(v, code));
    let open = row.as_ref().is_some_and(|d| d.text("state") == "open");
    match (row, facts) {
        (Some(d), Some(f)) if !open || *d.value("facts") != f => Some(update(&d, json!({"target_rev": rev_text(o.rev), "state": "open", "facts": f, "end_reason": null}))),
        (Some(d), None) if open => Some(update(&d, json!({"state": "ended", "end_reason": "lifted"}))),
        (None, Some(f)) => {
            let fields = object(json!({"target": id_text(o.id), "code": code, "target_rev": rev_text(o.rev), "state": "open", "facts": f}));
            let id = v.fresh(if code == DUE { 1 } else { 2 });
            Some(DecisionRow::Insert { id, kind: "diagnosis".into(), name: format!("{}/{}", o.name, code.to_lowercase()), about: None, fields })
        }
        (Some(_) | None, _) => None,
    }
}

/// Opens and ends what is to be told of the volume's backups. How long ago the newest was made, and how
/// many runs have failed since, is read where it is told: a run writes no more for it.
fn problems(v: &View<'_>, now: Now, row: &Seen, runs: &Runs) -> Option<Answer> {
    let o = v.object();
    let last = (runs.failures > 0).then(|| v.named("backup_run", row.text("last"))).flatten();
    let word = last.as_ref().and_then(|r| member(r, o.id)).and_then(|m| m["why"].as_str());
    let newest = row.int("newest_at");
    // It stays until a run is good: what the next failed for says nothing of the backups before.
    let gone = runs.failures > 0 && (word == Some(Why::HistoryGone.word()) || diagnosis(v, GONE).is_some_and(|d| d.text("state") == "open"));
    let gone = says(v, GONE, gone.then(|| json!({"volume": o.name, "newest": time(newest)})));
    let late = (backups::late(runs, v.times()) <= now.running).then(|| {
        let mut facts = json!({"volume": o.name, "period": runs.period.to_string()});
        if !row.text("newest").is_empty() {
            facts["newest"] = json!(time(newest));
        }
        if let Some(word) = word {
            facts["why"] = json!(word);
        }
        if let Some(why) = left_out(&candidate(v, o, None)) {
            facts["left_out"] = json!(why.word());
        }
        facts
    });
    let rows: Vec<DecisionRow> = [says(v, DUE, late), gone].into_iter().flatten().collect();
    (!rows.is_empty()).then(|| writes(v, &format!("what is wrong with the backups of volume {} is another by now", o.name), vec![read(row)], rows))
}

// ---- The order. ----

/// Where a volume's data is, by the row that has it. `here`: that row is of the node it is seen from.
fn data(at: Option<&Seen>, here: bool) -> Data {
    match at.map(|at| (at.text("state"), at.text("contents"))) {
        Some(("lost", _)) => Data::Lost,
        Some(("fixed", "existing")) if here => Data::Here,
        Some(("fixed", "existing")) => Data::Elsewhere,
        Some(_) | None => Data::NotMade,
    }
}

/// Why a person's ask for a backup of a volume is refused, in a word: no run would take it, and no wait
/// ends that. None: one may, though its node may first have to be heard.
pub fn no_backup(look: &Look<'_>, volume: &Seen) -> Result<Option<&'static str>, String> {
    let at = look.referring(volume.id, "volume_node", "volume")?.pop();
    let mounts = look.referring(volume.id, "workload", "mounts")?;
    let c = Candidate { on: volume.text("backup") == "on", data: data(at.as_ref(), true), mounted: !mounts.is_empty(), held: mounts.iter().all(holds), last_ms: 0 };
    if c.on && look.named("backup_target", "default")?.is_none() {
        return Ok(Some("no-target"));
    }
    if let Some(why) = left_out(&c) {
        return Ok(Some(why.word()));
    }
    let node = at.map(|at| look.node_of(at.id)).transpose()?.flatten();
    let facts = node.map(|node| look.referring(node, "node_facts", "node")).transpose()?.and_then(|mut all| all.pop());
    let makes = |f: &Seen| f.value("delivers").as_array().is_some_and(|all| all.iter().any(|d| d.as_str().and_then(Delivers::from_word) == Some(Delivers::Backups)));
    Ok(facts.is_some_and(|f| !makes(&f)).then_some("not-delivered"))
}

/// Whether each workload that mounts a volume is held. None: no workload mounts it.
fn held(v: &View<'_>, volume: &Seen) -> Option<bool> {
    let names = |w: &Seen| w.value("mounts").as_array().is_some_and(|m| m.iter().any(|m| m["volume"].as_str() == Some(&volume.name)));
    let mounts = |w: &&Seen| w.tenant == volume.tenant && w.live() && names(w) && v.refers(w, "mounts").get(&volume.name) == Some(&volume.id);
    let mut of = v.all("workload").iter().filter(mounts).map(holds).peekable();
    of.peek().is_some().then(|| of.all(|held| held))
}

/// A volume as one that a run may take, seen from a node. None: from its own.
fn candidate(v: &View<'_>, volume: &Seen, from: Option<Id>) -> Candidate {
    let at = v.all("volume_node").iter().find(|n| n.target == Some(volume.id));
    let here = from.is_none_or(|node| at.and_then(|at| v.node_of(at)) == Some(node));
    let held = held(v, volume);
    Candidate { on: volume.text("backup") == "on", data: data(at, here), mounted: held.is_some(), held: held == Some(true), last_ms: row_of(v, volume.id).map_or(0, |r| r.int("last_ms")) }
}

/// What is kept of a volume's runs.
fn row_of<'v>(v: &'v View<'_>, volume: Id) -> Option<&'v Seen> {
    v.all("volume_backup").iter().find(|r| r.target == Some(volume))
}

/// The live volumes that belong together with one, itself among them, and the workloads that link them.
fn set<'v>(v: &'v View<'_>, o: &Seen) -> (Vec<&'v Seen>, Vec<&'v Seen>) {
    let of_tenant = |kind| v.all(kind).iter().filter(|x| x.tenant == o.tenant && x.live()).collect::<Vec<&Seen>>();
    let (volumes, workloads) = (of_tenant("volume"), of_tenant("workload"));
    let place = |all: &[&Seen]| all.iter().enumerate().map(|(n, x)| (x.id, n)).collect::<BTreeMap<Id, usize>>();
    let (volume_at, workload_at) = (place(&volumes), place(&workloads));
    let refers = |w: &Seen, field: &str, at: &BTreeMap<Id, usize>| {
        let some = w.value(field).as_array().is_some_and(|all| !all.is_empty());
        some.then(|| v.refers(w, field)).into_iter().flatten().filter_map(|(_, id)| at.get(&id).copied()).collect()
    };
    let links: Vec<Workload> = workloads.iter().map(|w| Workload { calls: refers(w, "calls", &workload_at), mounts: refers(w, "mounts", &volume_at) }).collect();
    let Some(me) = volume_at.get(&o.id) else { return (Vec::new(), Vec::new()) };
    let Together { workloads: linked, volumes: set } = backups::together(*me, &links);
    (set.into_iter().map(|n| volumes[n]).collect(), linked.into_iter().map(|n| workloads[n]).collect())
}

/// Why no run is ordered now, and what may end that beside a change of what is read.
type NotNow = (Vec<Until>, String);

/// The run that this volume orders for its whole set: because it is due, or because a person asks.
fn order(v: &View<'_>, now: Now, target: &Seen, ask: Option<&BackupAsk>) -> Result<Decision, NotNow> {
    let o = v.object();
    let not = |why: String| (Vec::new(), why);
    let at = v.its("volume_node").next();
    let node = at.and_then(|at| v.node_of(at)).ok_or_else(|| not(format!("volume {} is not made yet", o.name)))?;
    let Some(on) = v.nodes().find(|n| n.row.id == node) else { return Err(not(format!("the node of volume {} was removed", o.name))) };
    let name = &on.row.name;
    // The run's instant is counted from when the node sees the order.
    if !matches!(on.state, NodeState::Heard { .. }) {
        return Err((vec![Until::Node(node)], format!("node {name} is not heard, so no run is ordered there")));
    }
    if !on.delivers.contains(&Delivers::Backups) {
        return Err((vec![Until::Node(node)], format!("the release of node {name} makes no backups")));
    }

    let (set, linked) = set(v, o);
    let lead = set.iter().position(|x| x.id == o.id).ok_or_else(|| not("the volume is deleted".to_owned()))?;
    let candidates: Vec<Candidate> = set.iter().map(|x| candidate(v, x, Some(node))).collect();
    if let Some(why) = left_out(&candidates[lead]) {
        return Err(not(format!("volume {} is in no run now: {}", o.name, why.word())));
    }
    let (go, left) = backups::members(lead, &candidates);

    let id = v.fresh(0);
    let stamp: String = time(now.wall).chars().filter(char::is_ascii_digit).collect();
    let (day, clock) = stamp.split_at_checked(8).unwrap_or((&stamp, ""));
    // Several sets of a tenant may be ordered in one second.
    let last: String = id.0[12..].iter().map(|b| format!("{b:02x}")).collect();
    let run = format!("{day}-{clock}-{last}");
    let (mut rows, mut members, mut reads) = (Vec::new(), Vec::new(), vec![read(target), read(on.row)]);
    for x in go.iter().map(|n| set[*n]) {
        // It is in no run until its own turn has made the row, and brought it to this target.
        let Some(row) = row_of(v, x.id) else { return Err(not(format!("volume {} is to be in the run, and has no row yet", x.name))) };
        if !row.text("run").is_empty() {
            return Err(not(format!("volume {} is in the run {}, which goes on", x.name, row.text("run"))));
        }
        if row.int("newest_no") != target.int("replacements") {
            return Err(not(format!("volume {} is to be in the run, and its row is of the target before", x.name)));
        }
        let (n, of) = part(v, x, row);
        members.push(json!({"volume": id_text(x.id), "name": x.name, "revision": rev_text(x.rev), "ended": "waiting", "read": format!("{n}/{of}")}));
        rows.push(update(row, json!({"run": run, "last_ms": now.running.max(1)})));
        reads.extend([Some(x), v.all("volume_node").iter().find(|n| n.target == Some(x.id)), Some(row)].into_iter().flatten().map(read));
    }
    // What the set was worked out from. A set of more than this is ordered from what is named.
    reads.extend(linked.iter().map(|w| read(w)).chain(left.iter().map(|(n, _)| read(set[*n]))));
    reads.truncate(READS);
    let left: Vec<Json> = left.iter().take(NAMED).map(|(n, why)| json!({"name": set[*n].name, "why": why.word()})).collect();
    let fields = object(json!({
        "lead": o.name, "node": name, "node_id": id_text(node), "node_name": name, "members": members, "left_out": left,
        "asked_by": ask.map_or("", |a| &a.by), "ask": ask.map_or_else(String::new, |a| id_text(a.id)),
        "ordered_at": now.wall, "ordered_ms": now.running, "target_no": target.int("replacements"), "state": "ordered",
    }));
    let of = if go.len() == 1 { format!("volume {}", o.name) } else { format!("{} volumes with {}", go.len(), o.name) };
    let reason = match ask {
        Some(a) => format!("{} asks for a backup of {}: the run {run} of {of} is ordered on {name}", a.by, o.name),
        None => format!("a backup of {} is due: the run {run} of {of} is ordered on {name}", o.name),
    };
    rows.insert(0, DecisionRow::Insert { id, kind: "backup_run".into(), name: run, about: None, fields });
    Ok(decision(v, &reason, reads, rows))
}

/// The part of its repository that the next run reads back. How large it is before the first backup is
/// not known, so not all of it is read then.
fn part(v: &View<'_>, volume: &Seen, row: &Seen) -> (i64, i64) {
    let sent = |r: Seen| member(&r, volume.id).and_then(|m| m["sent"].as_i64());
    let newest = Some(row.text("newest")).filter(|n| !n.is_empty()).and_then(|n| v.named("backup_run", n));
    let (bytes, sent) = newest.map_or((i64::MAX, 0), |r| (row.int("newest_bytes"), sent(r).unwrap_or(0)));
    let before = row.text("read_part").split_once('/').and_then(|(n, of)| Some((n.parse().ok()?, of.parse().ok()?)));
    backups::part(before, bytes, sent, volume.int("backup_every"))
}

// ---- A run in flight. ----

/// The line of a run's record for a volume.
fn member(run: &Seen, volume: Id) -> Option<&Json> {
    let id = id_text(volume);
    run.value("members").as_array()?.iter().find(|m| m["volume"].as_str() == Some(&id))
}

/// The good backup that a run has of a volume of this name. The run may be of another that had it: one
/// that this one was made from the backup of.
fn of_name<'r>(run: &'r Seen, name: &str) -> Option<&'r Json> {
    run.value("members").as_array()?.iter().find(|m| m["name"] == name && m["ended"] == "good")
}

/// A run goes on that the volume is in. The one that ordered it ends it, for all of its members.
fn flight(v: &View<'_>, now: Now, row: &Seen, target: Option<&Seen>) -> Answer {
    let (o, name) = (v.object(), row.text("run"));
    let Some(run) = v.named("backup_run", name) else { return nothing(&format!("the run {name} has no record")) };
    let (until, why) = if run.target == Some(o.id) {
        let node = parse_id(run.text("node_id")).unwrap_or(Id([0; 16]));
        let gone = withdrawn(v, &run, target);
        let said = v.backup_on(run.id, node).map_or(Said::Nothing, told);
        let f = Flight { ordered_ms: run.int("ordered_ms"), said, removed: v.state(node) == NodeState::Gone, withdrawn: gone.is_some() };
        match backups::comes(&f, now.running, v.times()) {
            Comes::Goes { until } => (vec![time_of(until), Until::Node(node)], format!("the run {name} goes on, on {}", run.text("node_name"))),
            Comes::Ends(said) => return ends(v, now, &run, &said),
            Comes::Withdrawn => return withdraws(v, now, &run, &gone.unwrap_or_default()),
        }
    } else {
        // Of a deleted volume no declared read tells that the run has ended.
        (vec![Until::Row(run.id)], format!("the run {name}, which another volume ordered, goes on"))
    };
    if !o.live() {
        return waits(now, until, why);
    }
    // That it takes too long is told while it does.
    let runs = runs(o, row);
    problems(v, now, row, &runs).unwrap_or_else(|| waits(now, until.into_iter().chain([time_of(backups::late(&runs, v.times()))]).collect(), why))
}

/// Why what a run was ordered for is no more. Only what its record names is looked at.
fn withdrawn(v: &View<'_>, run: &Seen, target: Option<&Seen>) -> Option<String> {
    match target {
        None => return Some("the backup target was deleted".to_owned()),
        Some(t) if t.int("replacements") != run.int("target_no") => return Some("the backup target was replaced".to_owned()),
        Some(_) => {}
    }
    run.value("members").as_array()?.iter().find_map(|m| {
        let (id, name) = (m["volume"].as_str().and_then(parse_id)?, m["name"].as_str().unwrap_or_default());
        let Some(volume) = v.all("volume").iter().find(|x| x.id == id && x.live()) else { return Some(format!("volume {name} was deleted")) };
        if held(v, volume) == Some(true) {
            return Some(format!("every workload that mounts volume {name} is held"));
        }
        let at = m["revision"].as_str().unwrap_or_default();
        let mut then = None;
        if rev_text(volume.rev) != at {
            v.history(volume, |x| {
                then = Some(x.int("replacements"));
                rev_text(x.rev) != at
            });
        }
        then.is_some_and(|then| then != volume.int("replacements")).then(|| format!("volume {name} was given up for lost"))
    })
}

/// What a node says, in the words of a run's record.
fn told(phase: &BackupPhase) -> Said<Good> {
    let int = |n: u64| i64::try_from(n).unwrap_or(i64::MAX);
    match phase {
        BackupPhase::Running => Said::Nothing,
        BackupPhase::Failed(fault) => Said::Failed(why(&fault.reason)),
        BackupPhase::Ended { after_ms, frozen_ms: _, members } => {
            let end = |end: &BackupEnd| match end {
                BackupEnd::Good { backup, bytes, sent, read } => Ended::Good(Good { backup: *backup, bytes: int(*bytes), sent: int(*sent), read: read.map(|Part { n, of }| format!("{n}/{of}")) }),
                BackupEnd::Failed(fault) => Ended::Failed(why(&fault.reason)),
            };
            Said::Ended { after_ms: int(*after_ms), members: members.as_slice().iter().map(|m| (m.volume.0, end(&m.end))).collect() }
        }
    }
}

/// Why a node could not make a volume from its backup, or back it up, in a word.
pub fn backup_why(of: &Reason) -> &'static str {
    why(of).word()
}

/// A node's reason, in one of the words that a record has. The words beside it name what is the root's,
/// such as the target: they are in the agent's log, and kept in memory for who reads the root.
fn why(of: &Reason) -> Why {
    match of {
        Reason::TargetUnreachable => Why::TargetUnreachable,
        Reason::TargetRefused => Why::TargetRefused,
        Reason::HistoryGone { .. } => Why::HistoryGone,
        Reason::NoRoom { .. } | Reason::VolumeNoRoom { .. } => Why::NoRoom,
        Reason::SnapshotFull { .. } => Why::SnapshotFull,
        Reason::NotFrozen => Why::NotFrozen,
        Reason::Unreadable { .. } => Why::Unreadable,
        Reason::CheckFailed { .. } => Why::CheckFailed,
        Reason::TimeOver => Why::Time,
        Reason::Cut => Why::Cut,
        Reason::ImageNotFound
        | Reason::ImageAuth
        | Reason::ImageUnreachable
        | Reason::ImageDigest { .. }
        | Reason::ImageForm { .. }
        | Reason::UserRange { .. }
        | Reason::UserUnknown
        | Reason::VolumeMissing { .. }
        | Reason::VolumeForeign { .. }
        | Reason::VolumeHeld { .. }
        | Reason::VolumeFailed { .. }
        | Reason::SecretMissing { .. }
        | Reason::FileDigest { .. }
        | Reason::PathToPeer { .. }
        | Reason::AddressMissing { .. }
        | Reason::PortTaken { .. }
        | Reason::ProviderRefused
        | Reason::ProviderUnreachable
        | Reason::NotDelivered
        | Reason::Tool { .. }
        | Reason::Internal => Why::NodeFailed,
    }
}

/// The end of a run: of its record, and of each member's row.
fn ends(v: &View<'_>, now: Now, run: &Seen, said: &Said<Good>) -> Answer {
    let named: Vec<&Json> = run.value("members").as_array().into_iter().flatten().collect();
    let ids: Vec<[u8; 16]> = named.iter().map(|m| m["volume"].as_str().and_then(parse_id).unwrap_or(Id([0; 16])).0).collect();
    let (state, each) = backups::each(&ids, said);
    let ordered = run.int("ordered_at");
    let instant = backups::instant(ordered, said, now.wall);
    let mut rows = Vec::new();
    let mut members = Vec::new();
    for ((m, id), end) in named.iter().zip(&ids).zip(&each) {
        let mut line = json!({"volume": m["volume"], "name": m["name"], "revision": m["revision"]});
        let mut its = json!({"run": "", "last": run.name, "ended_ms": now.running});
        let row = row_of(v, Id(*id));
        match end {
            Ended::Good(g) => {
                more(&mut line, json!({"ended": "good", "backup": hex(&g.backup), "bytes": g.bytes, "sent": g.sent}));
                let made = run.int("ordered_ms").saturating_add(instant - ordered);
                more(&mut its, json!({"newest": run.name, "newest_at": instant, "newest_ms": made, "newest_bytes": g.bytes, "failures": 0}));
                if let Some(read) = &g.read {
                    line["read"] = json!(read);
                    more(&mut its, json!({"read_part": read, "read_ms": now.running}));
                }
            }
            Ended::Failed(why) => {
                more(&mut line, json!({"ended": "failed", "why": why.word()}));
                its["failures"] = json!(row.map_or(0, |r| r.int("failures")).saturating_add(1));
            }
        }
        members.push(line);
        rows.extend(row.map(|r| update(r, its)));
    }
    let frozen = frozen(v, run);
    rows.insert(0, update(run, json!({"state": state.word(), "instant": instant, "frozen_ms": frozen, "members": members, "lead": null, "node": null})));
    let words: BTreeSet<&str> = members.iter().filter_map(|m| m["why"].as_str()).collect();
    let told = if words.is_empty() { String::new() } else { format!(": {}", words.into_iter().collect::<Vec<_>>().join(", ")) };
    writes(v, &format!("the run {} has ended, {}{told}", run.name, state.word()), Vec::new(), rows)
}

/// How long a run's node says that its volumes were frozen.
fn frozen(v: &View<'_>, run: &Seen) -> i64 {
    match parse_id(run.text("node_id")).and_then(|node| v.backup_on(run.id, node)) {
        Some(BackupPhase::Ended { frozen_ms, .. }) => i64::try_from(*frozen_ms).unwrap_or(i64::MAX),
        Some(BackupPhase::Running | BackupPhase::Failed(_)) | None => 0,
    }
}

/// The end of a run that is wanted no more. It is no failure, and what is left of its set is due at once.
fn withdraws(v: &View<'_>, now: Now, run: &Seen, why: &str) -> Answer {
    let ids = run.value("members").as_array().into_iter().flatten().filter_map(|m| m["volume"].as_str().and_then(parse_id));
    let rows = ids.filter_map(|id| row_of(v, id)).map(|r| update(r, json!({"run": "", "last": run.name, "last_ms": 0, "ended_ms": now.running})));
    let rows = [update(run, json!({"state": "withdrawn", "lead": null, "node": null}))].into_iter().chain(rows).collect();
    writes(v, &format!("the run {} is withdrawn: {why}", run.name), Vec::new(), rows)
}

// ---- Rows and answers. ----

fn update(row: &Seen, fields: Json) -> DecisionRow {
    DecisionRow::Update { id: row.id, prev: row.rev, fields: object(fields) }
}

fn more(of: &mut Json, fields: Json) {
    if let Some(of) = of.as_object_mut() {
        of.extend(object(fields));
    }
}

fn object(j: Json) -> Map<String, Json> {
    if let Json::Object(m) = j { m } else { Map::new() }
}

fn hex(h: &Hash) -> String {
    h.0.iter().map(|b| format!("{b:02x}")).collect()
}

fn read(o: &Seen) -> Read {
    Read { id: o.id, rev: o.rev }
}

fn decision(v: &View<'_>, reason: &str, reads: Vec<Read>, rows: Vec<DecisionRow>) -> Decision {
    let reads: BTreeMap<Id, Read> = [read(v.object())].into_iter().chain(reads).map(|r| (r.id, r)).collect();
    Decision { reason: reason.to_owned(), reads: reads.into_values().collect(), rows, own: Vec::new() }
}

fn writes(v: &View<'_>, reason: &str, reads: Vec<Read>, rows: Vec<DecisionRow>) -> Answer {
    Answer::Write(decision(v, reason, reads, rows))
}

fn nothing(why: &str) -> Answer {
    Answer::Nothing { why: why.to_owned() }
}

fn time_of(at: i64) -> Until {
    Until::Time { at, clock: Clock::Running }
}

/// Waits for what is still to come of these.
fn waits(now: Now, until: Vec<Until>, why: String) -> Answer {
    let until: Vec<Until> = until.into_iter().filter(|u| !matches!(u, Until::Time { at, .. } if *at <= now.running)).collect();
    if until.is_empty() { Answer::Nothing { why } } else { Answer::Wait { until, why } }
}
