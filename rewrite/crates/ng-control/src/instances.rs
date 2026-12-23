//! controller:instances: what `ng_decide::instances` is given, and the rows of what it answers.

use crate::room::charge;
use crate::{Answer, Clock, Controller, Decision, DecisionRow, NodeNow, Now, Said, Seen, Until, View, address, id_text};
use ng_decide::instances::{self, Act, Answer as Decided, Exit, Instance, Node, NodeState, Phase, Reason, Seen as Told, Until as Ends};
use ng_decide::outcomes::Fact;
use ng_model::{Id, Read};
use ng_nodeproto::bounded::UpTo;
use ng_nodeproto::v1::{Delivers, End, Exit as Ended, Phase as Doing, Readiness, User};
use serde_json::{Map, Value as Json, json};

pub(crate) struct Instances;

/// The instance's phase, as its row's `state` has it.
fn phase(state: &str) -> Phase {
    match state {
        "backoff" => Phase::Backoff,
        "done" => Phase::Done,
        "stopped" => Phase::Stopped,
        // The other states are written by later slices.
        _ => Phase::Placed,
    }
}

/// The facts a placement holds of its workload: what both have by one name, in what is declared
/// that this controller reads of each.
fn facts(of: &Seen, and: &Seen) -> Vec<(String, Fact)> {
    let both = of.fields().iter().filter(|(name, _)| and.fields().contains_key(*name));
    both.map(|(name, v)| (name.clone(), if v.is_null() { Fact::Absent } else { Fact::Json(v.to_string()) })).collect()
}

/// A workload's or a placement's `user`: `UID` or `UID:GID`. A user alone is in the group of its
/// own number. None: it is a name, which only the image could tell the number of.
pub fn user(text: &str) -> Option<User> {
    let (uid, gid) = text.split_once(':').unwrap_or((text, text));
    Some(User { uid: UpTo::new(uid.parse().ok()?)?, gid: UpTo::new(gid.parse().ok()?)? })
}

/// What a workload asks for that not every node can give, by the names it asks in.
fn asks(w: &Seen) -> Vec<(&'static str, Delivers)> {
    const OF: [(&str, Delivers); 7] = [
        ("scratch", Delivers::Scratch),
        ("files", Delivers::Files),
        ("secrets", Delivers::Secrets),
        ("secret_versions", Delivers::Secrets),
        ("mounts", Delivers::Volumes),
        ("calls", Delivers::Calls),
        ("outside", Delivers::Outside),
    ];
    let some = |v: &Json| match v {
        Json::Array(a) => !a.is_empty(),
        Json::Object(o) => !o.is_empty(),
        Json::Null | Json::Bool(_) | Json::Number(_) | Json::String(_) => false,
    };
    let ipv4 = w.value("ports").as_array().into_iter().flatten().any(|p| p["ipv4"] == Json::Bool(true));
    OF.into_iter().filter(|(field, _)| some(w.value(field))).chain(ipv4.then_some(("a port on IPv4 alone", Delivers::Ipv4Relay))).collect()
}

/// How the current generation ended, when its node has told it and the row does not hold it: the
/// last it told, where that generation ran more than once.
fn end_of<'a>(said: &'a Said, instance: &Seen) -> Option<&'a End> {
    said.ends.iter().rfind(|e| i64::try_from(e.generation) == Ok(instance.int("generation")))
}

fn told(said: &Said, instance: &Seen, now: Now) -> Told {
    let current = said.executions.iter().filter(|e| i64::try_from(e.generation) == Ok(instance.int("generation")));
    let ready = current.filter_map(|e| match &e.phase {
        Doing::Running { readiness: Readiness::Ready { for_ms }, .. } => Some(now.running.saturating_sub(i64::try_from(*for_ms).unwrap_or(i64::MAX))),
        Doing::Running { readiness: Readiness::NotReady { .. }, .. } | Doing::Fetching | Doing::Starting | Doing::Stopping | Doing::Ended | Doing::Failed(_) => None,
    });
    Told {
        current: said.current,
        here: !said.executions.is_empty(),
        ready_since: ready.min(),
        end: end_of(said, instance).map(|e| match e.exit {
            Ended::Code(c) => Exit::Code(c),
            Ended::Signal(s) => Exit::Signal(s),
            Ended::Lost => Exit::Lost,
        }),
    }
}

fn view(v: &View<'_>, now: Now) -> instances::View {
    let w = v.object();
    let instance = v.its("instance").next();
    let placement = v.its("placement").next();
    let asked = asks(w);
    let node = |n: NodeNow<'_>| {
        let facts = v.all("node_facts").iter().find(|f| f.name == n.row.name);
        Node {
            name: n.row.name.clone(),
            state: match n.state {
                crate::NodeState::NotYet => NodeState::NotYet,
                crate::NodeState::Silent { .. } => NodeState::Silent,
                crate::NodeState::Heard { .. } => {
                    let here = instance.filter(|i| i.text("node") == n.row.name);
                    NodeState::Heard(here.and_then(|i| Some(told(v.said(i.id)?, i, now))))
                }
            },
            runs_class: facts.is_some_and(|f| f.value("classes").as_array().is_some_and(|c| c.contains(w.value("isolation")))),
            lacks: asked.iter().filter(|(_, d)| !n.delivers.contains(d)).map(|(what, _)| (*what).to_owned()).collect(),
            free: n.free,
            held: placement.filter(|p| p.text("node") == n.row.name).map_or(0, charge),
        }
    };
    instances::View {
        name: w.name.clone(),
        live: w.live(),
        facts: placement.map_or_else(Vec::new, |p| facts(w, p)),
        memory: w.int("memory"),
        nodes: v.nodes().map(node).collect(),
        instance: instance.map(|i| Instance {
            node: i.text("node").to_owned(),
            generation: i.int("generation"),
            phase: phase(i.text("state")),
            failures: i.int("failures"),
            due_ms: i.int("due_ms"),
            placement: placement.map(|p| facts(p, w)),
            job: placement.is_some_and(|p| p.text("lifecycle") == "job"),
        }),
    }
}

/// What ends a wait, by the identities the runtime knows things by.
fn until(v: &View<'_>, end: Ends) -> Option<Until> {
    let instance = || v.its("instance").next();
    let node = |name: &str| v.node(name).map(|n| n.row.id);
    Some(match end {
        Ends::Time(at) => Until::Time { at, clock: Clock::Running },
        Ends::Node(name) => Until::Node(node(&name)?),
        Ends::Applied => Until::Applied { node: node(instance()?.text("node"))?, at: instance()?.index },
        Ends::Room(need) => Until::Room { need: u64::try_from(need).unwrap_or(0) },
    })
}

fn map(j: Json) -> Map<String, Json> {
    match j {
        Json::Object(m) => m,
        Json::Null | Json::Bool(_) | Json::Number(_) | Json::String(_) | Json::Array(_) => Map::new(),
    }
}

/// How the current generation ended, as the instance's row keeps it. `execution` is what tells the
/// node that its end is stored.
fn last_end(v: &View<'_>, instance: &Seen) -> Json {
    let Some(e) = v.said(instance.id).and_then(|said| end_of(said, instance)) else { return Json::Null };
    let (how, n) = match e.exit {
        Ended::Code(c) => ("code", c.to_string()),
        Ended::Signal(s) => ("signal", s.to_string()),
        Ended::Lost => ("lost", "true".to_owned()),
    };
    let mut out = map(json!({
        "execution": id_text(e.id.0),
        "generation": e.generation.to_string(),
        "node": instance.text("node"),
        "ended_at_ms": e.ended_at_ms.to_string(),
        "ran_ms": e.ran_ms.to_string(),
        "was_ready": e.was_ready.to_string(),
        "out_of_memory": e.out_of_memory.to_string(),
        "not_kept": e.not_kept.to_string(),
    }));
    out.insert(how.to_owned(), n.into());
    out.into()
}

/// The name of a workload's instance: `NAME/0-` and the end of the workload's identity. A name is
/// free as soon as its object is deleted (ADR 0008), while what ran for that object is there until
/// its node says it is gone. So one made again under the name gets an instance of another name, and
/// one workload never gets two.
fn name(w: &Seen) -> String {
    let id = id_text(w.id);
    format!("{}/0-{}", w.name, &id[id.len() - 8..])
}

fn rows(v: &View<'_>, act: Act) -> Vec<DecisionRow> {
    let w = v.object();
    let (first, second) = (v.fresh(0), v.fresh(1));
    let place = |id: Id, instance: (Id, &str), node: &str, generation: i64, reason: &str, backoff_ms: i64| DecisionRow::Insert {
        id,
        kind: "placement".to_owned(),
        name: format!("{}.{generation}", instance.1),
        fields: map(json!({
            "workload": w.name, "instance": id_text(instance.0), "node": node, "generation": generation, "reason": reason, "backoff_ms": backoff_ms
        })),
    };
    if let Act::Place { node } = &act {
        // A node is an object of the root tenant and of no other.
        let Some(root) = v.node(node).map(|n| n.row.tenant) else { return Vec::new() };
        let instance = DecisionRow::Insert {
            id: first,
            kind: "instance".to_owned(),
            name: name(w),
            fields: map(json!({
                "workload": w.name, "generation": 1, "placement": id_text(second), "state": "placed", "node": node,
                "address": address::of_instance(root, first).to_string()
            })),
        };
        return vec![instance, place(second, (first, &name(w)), node, 1, "first", 0)];
    }
    let Some(i) = v.its("instance").next() else { return Vec::new() };
    let update = |fields: Json| DecisionRow::Update { id: i.id, prev: i.rev, fields: map(fields) };
    let ends = |kind| v.its(kind).map(|r| DecisionRow::End { id: r.id, prev: r.rev });
    match act {
        Act::Place { .. } => Vec::new(),
        Act::Next { reason, failures } => {
            let generation = i.int("generation") + 1;
            let (reason, waited) = match reason {
                Reason::Failure => ("failure", i.int("backoff_ms")),
                Reason::Revision => ("revision", 0),
            };
            let fields = json!({"generation": generation, "placement": id_text(first), "state": "placed", "failures": failures, "backoff_ms": 0, "due_ms": 0});
            ends("placement").chain([update(fields), place(first, (i.id, &i.name), i.text("node"), generation, reason, waited)]).collect()
        }
        Act::Backoff { failures, wait_ms, due_ms } => {
            vec![update(json!({"state": "backoff", "failures": failures, "backoff_ms": wait_ms, "due_ms": due_ms, "last_end": last_end(v, i)}))]
        }
        Act::Done => vec![update(json!({"state": "done", "failures": 0, "last_end": last_end(v, i)}))],
        Act::Reset => vec![update(json!({"failures": 0}))],
        Act::Withdraw => ends("placement").chain([update(json!({"state": "stopped"}))]).collect(),
        Act::Remove => ends("instance").collect(),
    }
}

impl Controller for Instances {
    fn name(&self) -> &'static str {
        "instances"
    }

    fn decide(&self, v: &View<'_>, now: Now) -> Answer {
        let w = v.object();
        if w.kind != "workload" {
            return Answer::Nothing { why: format!("a {} is on no node in this release", w.kind) };
        }
        match instances::decide(&view(v, now), now.running) {
            Decided::Nothing(why) => Answer::Nothing { why },
            Decided::Wait(ends, why) => Answer::Wait { until: ends.into_iter().filter_map(|end| until(v, end)).collect(), why },
            Decided::Do(act, reason) => {
                let read = |r: &Seen| Read { id: r.id, rev: r.rev };
                let reads = [w].into_iter().chain(v.its("instance")).chain(v.its("placement")).map(read).collect();
                Answer::Write(Decision { reason, reads, rows: rows(v, act) })
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use ng_decide::outcomes::{ADDED, COPIES};
    use ng_kinds::{display, seed};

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
    }
}
