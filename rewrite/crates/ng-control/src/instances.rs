//! controller:instances: what `ng_decide::instances` is given, and the rows of what it answers. It
//! acts on volumes too, for what their node says of them (`ng_decide::volumes`).

use crate::{Answer, Clock, Controller, Decision, DecisionRow, NodeNow, NodeState, Now, Said, Seen, Until, View, VolumeNow, address, fit, id_text};
use ng_decide::copies::IDENTITIES;
use ng_decide::instances::{self, Act, Answer as Decided, Exit, Instance, Need, Phase, Reason, Seen as Told, Until as Ends, counts};
use ng_decide::volumes::{self, Act as Kept, Answer as Settled, Said as Tells, State as Holds, Until as Comes};
use ng_model::{Id, Read};
use ng_nodeproto::bounded::UpTo;
use ng_nodeproto::v1::{End, ExecState, Exit as Ended, Phase as Doing, Readiness, Reason as Why, User, VolumePhase};
use serde_json::{Map, Value as Json, json};

pub(crate) struct Instances;

/// The most executions of one generation that its row names. An end that is told once more after
/// that many later ones would be counted again.
const COUNTED: usize = 20;

/// The instance's phase, as its row's `state` has it.
pub(crate) fn phase(state: &str) -> Phase {
    match state {
        "backoff" => Phase::Backoff,
        "done" => Phase::Done,
        "stopped" => Phase::Stopped,
        "held" => Phase::Held,
        "waiting" => Phase::Waiting,
        _ => Phase::Placed,
    }
}

/// A workload's or a placement's `user`: `UID` or `UID:GID`. A user alone is in the group of its
/// own number. None: it is a name, which only the image could tell the number of.
pub fn user(text: &str) -> Option<User> {
    let (uid, gid) = text.split_once(':').unwrap_or((text, text));
    Some(User { uid: UpTo::new(uid.parse().ok()?)?, gid: UpTo::new(gid.parse().ok()?)? })
}

/// The executions of the current generation whose ends the row counts already.
fn counted(instance: &Seen) -> &str {
    let last = instance.value("last_end");
    if last["generation"].as_str().and_then(|g| g.parse().ok()) == Some(instance.int("generation")) { last["ends"].as_str().unwrap_or_default() } else { "" }
}

/// How the current generation ended, as its node has told it and the row does not count it yet:
/// more than once where the node was cut off, the oldest first.
fn ends<'a>(said: &'a Said, instance: &'a Seen) -> impl DoubleEndedIterator<Item = &'a End> {
    let (generation, counted) = (instance.int("generation"), counted(instance));
    said.ends.iter().filter(move |e| i64::try_from(e.generation) == Ok(generation) && !counts(counted, &id_text(e.id.0)))
}

/// The executions of the current generation that have not ended. An end may come before the report
/// that no longer has its execution running.
pub(crate) fn current<'a>(said: &'a Said, instance: &'a Seen) -> impl DoubleEndedIterator<Item = &'a ExecState> {
    let (generation, counted) = (instance.int("generation"), counted(instance));
    let over = move |e: &ExecState| matches!(e.phase, Doing::Ended) || said.ends.iter().any(|x| x.id == e.id) || counts(counted, &id_text(e.id.0));
    said.executions.iter().filter(move |e| i64::try_from(e.generation) == Ok(generation) && !over(e))
}

/// Since when an instance is ready, by the executions of its current generation.
pub(crate) fn ready_since(said: &Said, instance: &Seen) -> Option<i64> {
    current(said, instance).filter_map(|e| said.kept.get(&e.id)?.ready_since).min()
}

fn told(said: &Said, instance: &Seen) -> Told {
    let new: Vec<&End> = ends(said, instance).collect();
    Told {
        current: said.current,
        here: !said.executions.is_empty(),
        older: said.executions.iter().any(|e| i64::try_from(e.generation) != Ok(instance.int("generation"))),
        ready_since: ready_since(said, instance),
        end: new.last().map(|e| match e.exit {
            Ended::Code(c) => Exit::Code(c),
            Ended::Signal(s) => Exit::Signal(s),
            Ended::Lost => Exit::Lost,
        }),
        ran_ms: new.last().map_or(0, |e| i64::try_from(e.ran_ms).unwrap_or(i64::MAX)),
        ends: i64::try_from(new.len()).unwrap_or(i64::MAX),
        runs: current(said, instance).next().is_some(),
    }
}

fn view(v: &View<'_>) -> instances::View {
    let w = v.object();
    let instance = v.its("instance").next();
    let placement = v.its("placement").next();
    let on = instance.map(|i| (i, fit::on(v, i)));
    let placed = on.as_ref().is_some_and(|(_, on)| v.state(Id(on.id)) != NodeState::Gone);
    instances::View {
        name: w.name.clone(),
        live: w.live(),
        held: w.text("hold") == "recovering",
        facts: placement.map_or_else(Vec::new, |p| fit::declared(v, p)),
        memory: w.int("memory"),
        volumes: fit::volumes(v, |x, node| !placed && matches!(v.volume_on(x, node), Some(VolumeNow { phase: Some(VolumePhase::Mounted), .. }))),
        nodes: fit::nodes(v, |n| {
            let (here, _) = on.as_ref().filter(|(_, on)| on.id == n.row.id.0)?;
            Some(told(v.said(here.id)?, here))
        }),
        instance: on.as_ref().map(|(i, on)| Instance {
            id: i.id.0,
            node: on.clone(),
            generation: i.int("generation"),
            phase: phase(i.text("state")),
            failures: i.int("failures"),
            due_ms: i.int("due_ms"),
            placement: placement.map(|p| fit::placed(v, p)),
            memory: placement.map_or(0, |p| p.int("memory")),
            job: placement.is_some_and(|p| p.text("lifecycle") == "job"),
        }),
    }
}

/// What ends a wait, by the identities the runtime knows things by.
fn until(v: &View<'_>, end: Ends) -> Option<Until> {
    let instance = || v.its("instance").next();
    Some(match end {
        Ends::Time(at) => Until::Time { at, clock: Clock::Running },
        Ends::Node(id) => Until::Node(Id(id)),
        Ends::Applied => Until::Applied { node: v.node_of(instance()?)?, at: instance()?.index },
        Ends::Room(need) => room(need),
    })
}

pub(crate) fn room(need: Need) -> Until {
    Until::Room { memory: u64::try_from(need.memory).unwrap_or(0), volumes: u64::try_from(need.volumes).unwrap_or(0) }
}

fn map(j: Json) -> Map<String, Json> {
    match j {
        Json::Object(m) => m,
        Json::Null | Json::Bool(_) | Json::Number(_) | Json::String(_) | Json::Array(_) => Map::new(),
    }
}

/// How the current generation ended last, as the instance's row keeps it, with every execution of
/// it whose end is counted: that is what tells the node that an end is stored.
fn last_end(v: &View<'_>, instance: &Seen) -> Json {
    let Some(said) = v.said(instance.id) else { return Json::Null };
    let Some(e) = ends(said, instance).next_back() else { return Json::Null };
    let (how, n) = match e.exit {
        Ended::Code(c) => ("code", c.to_string()),
        Ended::Signal(s) => ("signal", s.to_string()),
        Ended::Lost => ("lost", "true".to_owned()),
    };
    let new: Vec<String> = ends(said, instance).map(|e| id_text(e.id.0)).collect();
    let all: Vec<&str> = counted(instance).split_whitespace().chain(new.iter().map(String::as_str)).collect();
    let mut out = map(json!({
        "execution": id_text(e.id.0),
        "ends": all[all.len().saturating_sub(COUNTED)..].join(" "),
        "generation": e.generation.to_string(),
        "node": instance.text("node"),
        "node_id": v.node_of(instance).map(id_text).unwrap_or_default(),
        "ended_at_ms": e.ended_at_ms.to_string(),
        "ran_ms": e.ran_ms.to_string(),
        "was_ready": e.was_ready.to_string(),
        "out_of_memory": e.out_of_memory.to_string(),
        "process_limit": e.process_limit.to_string(),
        "not_kept": e.not_kept.to_string(),
    }));
    out.insert(how.to_owned(), n.into());
    if let Some(ms) = said.kept.get(&e.id).and_then(|k| k.ready_ms).filter(|_| e.was_ready) {
        out.insert("ready_ms".into(), ms.to_string().into());
    }
    out.into()
}

/// Whether an execution of the current generation was ready for long enough to count as one that
/// works.
fn worked(v: &View<'_>, instance: &Seen) -> bool {
    let Some(said) = v.said(instance.id) else { return false };
    let its = |id, generation| i64::try_from(generation) == Ok(instance.int("generation")) && said.kept.get(&id).and_then(|k| k.ready_ms).is_some_and(|ms| ms >= v.times().settle);
    let now = |e: &ExecState| match &e.phase {
        Doing::Running { readiness: Readiness::Ready { for_ms }, .. } => i64::try_from(e.generation) == Ok(instance.int("generation")) && i64::try_from(*for_ms).is_ok_and(|ms| ms >= v.times().settle),
        Doing::Running { readiness: Readiness::NotReady { .. }, .. } | Doing::Fetching | Doing::Starting | Doing::Stopping | Doing::Ended | Doing::Failed(_) => false,
    };
    said.executions.iter().any(|e| now(e) || its(e.id, e.generation)) || said.ends.iter().any(|e| its(e.id, e.generation))
}

/// The name of a workload's instance: `NAME/0-` and the end of the workload's identity. A name is
/// free as soon as its object is deleted (ADR 0008), while what ran for that object is there until
/// its node says it is gone. So one made again under the name gets an instance of another name, and
/// one workload never gets two.
fn name(w: &Seen) -> String {
    format!("{}/0-{}", w.name, short(w.id))
}

fn short(id: Id) -> String {
    let id = id_text(id);
    id[id.len() - 8..].to_owned()
}

/// The rows that fix the volumes which are on no node yet, each about its volume. They are named as
/// instances are, since a deleted volume is on its node for a while.
fn fixed(v: &View<'_>, node: &str) -> impl Iterator<Item = DecisionRow> {
    let there = |x: &Seen| v.all("volume_node").iter().any(|n| n.target == Some(x.id));
    v.all("volume").iter().filter(move |x| !there(x)).zip(FIRST_VOLUME..).map(move |(x, n)| DecisionRow::Insert {
        id: v.fresh(n),
        kind: "volume_node".to_owned(),
        name: format!("{}/{}", x.name, short(x.id)),
        about: Some(x.id),
        fields: map(json!({"volume": x.name, "node": node, "replacement": x.value("replacements")})),
    })
}

/// A volume that is made from a backup or of a copy has its place by itself, on the node that the backup was
/// made on or that has the copy: the workloads that mount it are held, and place nothing.
fn comes_back(v: &View<'_>) -> Answer {
    let x = v.object();
    let Some(on) = v.nodes().find(|n| id_text(n.row.id) == x.text("from_node")) else {
        return Answer::Nothing { why: format!("volume {} is to be made on a node that was removed", x.name) };
    };
    // A copy has its room already.
    let (from, bytes) = if x.text("from_copy").is_empty() { ("from a backup", x.int("size")) } else { ("of a copy that was set aside", 0) };
    if bytes > on.volumes {
        return Answer::Wait { until: vec![room(Need { memory: 0, volumes: bytes })], why: format!("volume {} waits for room on {}", x.name, on.row.name) };
    }
    let fields = map(json!({"volume": x.name, "node": on.row.name, "replacement": x.value("replacements")}));
    let row = DecisionRow::Insert { id: v.fresh(0), kind: "volume_node".to_owned(), name: format!("{}/{}", x.name, short(x.id)), about: None, fields };
    let reads = [x, on.row].map(|r| Read { id: r.id, rev: r.rev }).to_vec();
    Answer::Write(Decision { reason: format!("volume {} is made {from} on {}", x.name, on.row.name), reads, rows: vec![row], own: Vec::new() })
}

/// The number of the first volume's row among the identities one invocation makes.
const FIRST_VOLUME: u8 = 2;

/// The node that a generation is placed on by this. None: it places none.
fn placed_on<'a>(v: &'a View<'_>, act: &Act) -> Option<NodeNow<'a>> {
    let id = match act {
        Act::Place { node } | Act::Again { node, .. } => Id(*node),
        Act::Next { .. } => v.node_of(v.its("instance").next()?)?,
        Act::Settle { .. } | Act::Leave | Act::Backoff { .. } | Act::Runs { .. } | Act::Done | Act::Reset | Act::Withdraw | Act::Hold | Act::Remove => return None,
    };
    v.nodes().find(|n| n.row.id == id)
}

/// `on` is the node that the act places a generation on.
fn rows(v: &View<'_>, act: Act, on: Option<&Seen>) -> Vec<DecisionRow> {
    let w = v.object();
    let (first, second) = (v.fresh(0), v.fresh(1));
    let mut sizes = instances::sizes(w.int("memory"));
    if let Act::Next { charge, .. } = act {
        sizes.charge = charge;
    }
    let place = |id: Id, instance: (Id, &str), node: &str, generation: i64, reason: &str, backoff_ms: i64| DecisionRow::Insert {
        id,
        kind: "placement".to_owned(),
        name: format!("{}.{generation}", instance.1),
        about: None,
        fields: map(json!({
            "workload": w.name, "instance": id_text(instance.0), "node": node, "generation": generation, "reason": reason, "backoff_ms": backoff_ms,
            "limit": sizes.limit, "charge": sizes.charge, IDENTITIES: fit::identities(v)
        })),
    };
    if let Act::Place { .. } = &act {
        let Some(node) = on else { return Vec::new() };
        // A node is an object of the root tenant and of no other.
        let (root, node) = (node.tenant, node.name.as_str());
        let instance = DecisionRow::Insert {
            id: first,
            kind: "instance".to_owned(),
            name: name(w),
            about: None,
            fields: map(json!({
                "workload": w.name, "generation": 1, "placement": id_text(second), "state": "placed", "node": node,
                "address": address::of_instance(root, first).to_string()
            })),
        };
        return [instance, place(second, (first, &name(w)), node, 1, "first", 0)].into_iter().chain(fixed(v, node)).collect();
    }
    let Some(i) = v.its("instance").next() else { return Vec::new() };
    // Which generation worked last is kept with whatever ends one, for what is said of a later one.
    let update = |fields: Json, ends: bool| {
        let mut fields = map(fields);
        if ends && worked(v, i) {
            fields.insert("ready_generation".into(), i.value("generation").clone());
        }
        DecisionRow::Update { id: i.id, prev: i.rev, fields }
    };
    let ends = |kind| v.its(kind).map(|r| DecisionRow::End { id: r.id, prev: r.rev });
    let next = |reason, more: Json| {
        let Some(node) = on.map(|n| n.name.as_str()) else { return Vec::new() };
        let generation = i.int("generation") + 1;
        let (reason, waited) = match reason {
            Reason::Failure => ("failure", i.int("backoff_ms")),
            Reason::Revision => ("revision", 0),
            Reason::Lifted => ("lifted", 0),
            Reason::Lost => ("lost", 0),
        };
        let mut fields = json!({"generation": generation, "placement": id_text(first), "state": "placed", "backoff_ms": 0, "due_ms": 0});
        map(more).into_iter().for_each(|(name, value)| fields[name] = value);
        ends("placement").chain([update(fields, true), place(first, (i.id, &i.name), node, generation, reason, waited)]).chain(fixed(v, node)).collect()
    };
    match act {
        Act::Place { .. } => Vec::new(),
        Act::Next { reason, failures, charge: _ } => next(reason, json!({"failures": failures})),
        Act::Settle { charge } => v.its("placement").map(|p| DecisionRow::Update { id: p.id, prev: p.rev, fields: map(json!({"charge": charge})) }).collect(),
        // It keeps its row, and so its identity and its address. That it was lost is no failure, and
        // those it had are not forgotten.
        Act::Again { node: _, reason } => next(reason, json!({"node": on.map(|n| &n.name)})),
        Act::Leave => ends("placement").chain([update(json!({"state": "waiting", "backoff_ms": 0, "due_ms": 0}), true)]).collect(),
        Act::Backoff { failures, wait_ms, due_ms } => {
            vec![update(json!({"state": "backoff", "failures": failures, "backoff_ms": wait_ms, "due_ms": due_ms, "last_end": last_end(v, i)}), true)]
        }
        Act::Runs { failures } => {
            let mut fields = json!({"state": "placed", "failures": failures, "backoff_ms": 0, "due_ms": 0});
            // In a backoff its end is stored already.
            if let end @ Json::Object(_) = last_end(v, i) {
                fields["last_end"] = end;
            }
            vec![update(fields, true)]
        }
        Act::Done => vec![update(json!({"state": "done", "failures": 0, "last_end": last_end(v, i)}), true)],
        Act::Reset => vec![update(json!({"failures": 0}), false)],
        Act::Withdraw => ends("placement").chain([update(json!({"state": "stopped"}), true)]).collect(),
        // Of one whose node was removed the placement stands until now.
        Act::Hold => ends("placement").chain([update(json!({"state": "held"}), false)]).collect(),
        Act::Remove => ends("placement").chain(ends("instance")).collect(),
    }
}

/// What a volume's node says of it, for the row that fixes it there.
fn volume(v: &View<'_>, now: Now) -> Answer {
    let x = v.object();
    let Some(row) = v.its("volume_node").next() else {
        return if x.live() && !x.text("from_node").is_empty() { comes_back(v) } else { Answer::Nothing { why: format!("volume {} is on no node", x.name) } };
    };
    let node = v.node_of(row);
    let on = node.and_then(|node| v.volume_on(x, node));
    let scarce = on.and_then(|on| on.group).is_some_and(|(used, free)| volumes::scarce(used, free));
    // What was deleted may have to wait for others, which no declared read leads to.
    let aside = !x.live() && row.text("state") == "aside";
    let first = node.filter(|_| aside && scarce).and_then(|node| v.first_aside(node));
    let restoring = if aside { v.restoring(x.tenant) } else { Vec::new() };
    let gone = on.and_then(|on| on.phase).is_some_and(|phase| matches!(phase, VolumePhase::Gone));
    let becomes = if gone && !x.live() { v.becomes(x) } else { None };
    let answer = volumes::decide(
        &volumes::View {
            name: x.name.clone(),
            live: x.live(),
            node: row.text("node").to_owned(),
            removed: node.is_none_or(|node| v.state(node) == NodeState::Gone),
            existing: row.text("contents") == "existing",
            state: match row.text("state") {
                "aside" => Holds::Aside,
                "removing" => Holds::Removing,
                "lost" => Holds::Lost,
                _ => Holds::Fixed,
            },
            due_ms: row.int("due_ms"),
            declared: x.int("replacements"),
            replaced: row.int("replacement"),
            said: on.map(|on| match on.phase {
                Some(VolumePhase::Made | VolumePhase::Mounted) => Tells::Made,
                Some(VolumePhase::Aside) => Tells::Aside,
                Some(VolumePhase::Gone) => Tells::Gone,
                Some(VolumePhase::Failed(f)) if matches!(f.reason, Why::VolumeMissing { .. }) => Tells::Missing,
                Some(VolumePhase::NotReady | VolumePhase::Making { .. } | VolumePhase::Failed(_)) | None => Tells::Nothing,
            }),
            scarce,
            first: first == Some(row.id),
            kept: aside.then(|| v.kept(x, row.int("due_ms"), &restoring)).flatten(),
            becomes: becomes.is_some(),
        },
        now.running,
        v.times(),
    );
    let known = |end| match end {
        Comes::Node => node.into_iter().map(Until::Node).collect(),
        Comes::Time(at) => vec![Until::Time { at, clock: Clock::Running }],
        Comes::First => first.into_iter().map(Until::Row).collect(),
        Comes::Whole => restoring.iter().copied().chain(becomes).map(Until::Row).collect(),
    };
    let update = |fields: Json| DecisionRow::Update { id: row.id, prev: row.rev, fields: map(fields) };
    match answer {
        Settled::Nothing(why) => Answer::Nothing { why },
        Settled::Wait(ends, why) => Answer::Wait { until: ends.into_iter().flat_map(known).collect(), why },
        Settled::Do(act, reason) => {
            let row = match act {
                Kept::Exists => update(json!({"contents": "existing"})),
                Kept::Lost => update(json!({"state": "lost"})),
                Kept::Found => update(json!({"state": "fixed", "replacement": x.value("replacements")})),
                Kept::Anew => update(json!({"state": "fixed", "contents": "new", "replacement": x.value("replacements")})),
                Kept::Aside { due_ms } => update(json!({"state": "aside", "due_ms": due_ms})),
                Kept::Remove => update(json!({"state": "removing"})),
                Kept::Forget => DecisionRow::End { id: row.id, prev: row.rev },
            };
            Answer::Write(Decision { reason, reads: vec![Read { id: x.id, rev: x.rev }], rows: vec![row], own: Vec::new() })
        }
    }
}

impl Controller for Instances {
    fn name(&self) -> &'static str {
        "instances"
    }

    fn decide(&self, v: &View<'_>, now: Now) -> Answer {
        let w = v.object();
        if w.kind == "volume" {
            return volume(v, now);
        }
        match instances::decide(&view(v), now.running, v.times()) {
            Decided::Nothing(why) => Answer::Nothing { why },
            Decided::Wait(ends, why) => Answer::Wait { until: ends.into_iter().filter_map(|end| until(v, end)).collect(), why },
            Decided::Do(act, reason) => {
                let read = |r: &Seen| Read { id: r.id, rev: r.rev };
                // A node that is removed before this is judged refuses it.
                let node = placed_on(v, &act).map(|n| n.row);
                let on = [w].into_iter().chain(v.its("instance")).chain(v.its("placement")).chain(v.all("volume")).chain(v.all("volume_node")).chain(node);
                Answer::Write(Decision { reason, reads: on.map(read).collect(), rows: rows(v, act, node), own: Vec::new() })
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use ng_decide::copies::{ADDED, COPIES, NAMING};
    use ng_kinds::{display, ref_paths, seed};

    /// A copy the comparison does not know would change what a node is sent and restart nothing.
    /// Once a default here moves, its line in `ADDED` keeps the older one, and is no longer
    /// compared.
    #[test]
    fn every_copied_fact_is_compared() {
        let seed = seed().expect("the seed");
        let kind = |name: &str| seed.kinds.iter().find(|k| k.name == name).map(|k| &k.def).expect("a kind");
        let known: Vec<String> = COPIES.iter().chain(ADDED.iter().map(|(name, _)| name)).map(|name| format!("workload.{name}")).collect();
        assert_eq!(kind("placement").copies, known);
        for (name, before) in ADDED {
            let f = kind("workload").field(name).expect("a field");
            assert_eq!(display(&f.ty, f.default.as_ref().expect("a default")).to_string(), before);
        }
        // Those that name objects. A file's content is named by its hash, and is never another.
        let mut naming = Vec::new();
        for f in kind("placement").fields.iter().filter(|f| COPIES.contains(&f.name.as_str()) && f.name != "files") {
            ref_paths(&f.ty, "", &mut naming);
        }
        assert_eq!(naming.len(), NAMING.len(), "{naming:?}");
    }
}
