//! controller:instances: what `ng_decide::instances` is given, and the rows of what it answers.

use crate::{Answer, Clock, Controller, Decision, DecisionRow, Heard, Now, Seen, View, address, id_text};
use ng_decide::instances::{Act, Exit, Instance, Node, Phase, Reason, Seen as Said, free};
use ng_decide::instances::{self, Answer as Decided};
use ng_decide::outcomes::Fact;
use ng_nodeproto::bounded::UpTo;
use ng_nodeproto::v1::{End, ExecId, Exit as Ended, Phase as Doing, Readiness, User};
use ng_model::{Id, Read};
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
    let both = of.fields.iter().filter(|(name, _)| and.fields.contains_key(*name));
    both.map(|(name, v)| (name.clone(), if v.is_null() { Fact::Absent } else { Fact::Json(v.to_string()) })).collect()
}

/// What a workload may ask for that no node delivers yet.
const BEYOND: [&str; 7] = ["mounts", "secrets", "secret_versions", "files", "scratch", "calls", "outside"];

/// A workload's or a placement's `user`: `UID` or `UID:GID`. A user alone is in the group of its
/// own number. None: it is a name, which only the image could tell the number of.
pub fn user(text: &str) -> Option<User> {
    let (uid, gid) = text.split_once(':').unwrap_or((text, text));
    Some(User { uid: UpTo::new(uid.parse().ok()?)?, gid: UpTo::new(gid.parse().ok()?)? })
}

fn beyond(w: &Seen) -> Option<String> {
    let asks = |v: &Json| match v {
        Json::Array(a) => !a.is_empty(),
        Json::Object(o) => !o.is_empty(),
        Json::Null | Json::Bool(_) | Json::Number(_) | Json::String(_) => false,
    };
    let named = Some(w.text("user")).filter(|u| !u.is_empty() && user(u).is_none());
    let ipv4 = || w.value("ports").as_array().is_some_and(|ports| ports.iter().any(|p| p["ipv4"] == Json::Bool(true)));
    let field = BEYOND.iter().find(|f| asks(w.value(f))).map(|f| (*f).to_owned());
    field.or_else(|| ipv4().then(|| "a port on IPv4 alone".to_owned())).or_else(|| named.map(|u| format!("the user {u}")))
}

fn tenths(allowed: &str) -> i64 {
    allowed.replace('.', "").parse().unwrap_or(10)
}

/// The current generation's end, when its node has told it and the row does not hold it.
fn end_of<'a>(v: &'a View<'_>, node: Id, instance: &Seen) -> Option<(&'a ExecId, &'a End)> {
    let ends = v.ends.iter().filter(|(_, (from, e))| *from == node && e.instance == instance.id);
    let current = ends.filter(|(_, (_, e))| i64::try_from(e.generation) == Ok(instance.int("generation")));
    current.map(|(id, (_, e))| (id, e)).next_back()
}

fn said(v: &View<'_>, (node, heard): (Id, &Heard), instance: &Seen) -> Said {
    let mine = || heard.report.executions.iter().filter(|e| e.instance == instance.id);
    let current = mine().filter(|e| i64::try_from(e.generation) == Ok(instance.int("generation")));
    let ready = current.filter_map(|e| match &e.phase {
        Doing::Running { readiness: Readiness::Ready { for_ms }, .. } => Some(heard.came.saturating_sub(i64::try_from(*for_ms).unwrap_or(i64::MAX))),
        Doing::Running { readiness: Readiness::NotReady { .. }, .. } | Doing::Fetching | Doing::Starting | Doing::Stopping | Doing::Ended | Doing::Failed(_) => None,
    });
    Said {
        current: heard.matches >= instance.index,
        here: mine().next().is_some(),
        ready_since: ready.min(),
        end: end_of(v, node, instance).map(|(_, e)| match e.exit {
            Ended::Code(c) => Exit::Code(c),
            Ended::Signal(s) => Exit::Signal(s),
            Ended::Lost => Exit::Lost,
        }),
    }
}

/// The memory that the placements of other workloads are charged on a node.
fn charged(v: &View<'_>, node: &str) -> i64 {
    let others = v.all("placement").iter().filter(|p| p.target != Some(v.object.id) && p.text("node") == node);
    others.map(|p| p.int("memory").saturating_add(instances::PER_INSTANCE)).sum()
}

fn view(v: &View<'_>) -> instances::View {
    let w = v.object;
    let instance = v.its("instance").next();
    let placement = v.its("placement").next();
    let nodes = v.all("node_facts").iter().filter_map(|f| {
        let node = v.node(&f.name)?;
        v.heard(&f.name)?;
        let memory = f.value("memory");
        let figure = |name: &str| memory[name].as_i64().unwrap_or(0);
        Some(Node {
            name: f.name.clone(),
            runs_class: f.value("classes").as_array().is_some_and(|c| c.contains(w.value("isolation"))),
            free: free(figure("offered"), figure("kept"), tenths(node.text("memory_overcommit")), charged(v, &f.name)),
        })
    });
    instances::View {
        name: w.name.clone(),
        live: w.live(),
        facts: placement.map_or_else(Vec::new, |p| facts(w, p)),
        memory: w.int("memory"),
        beyond: beyond(w),
        nodes: nodes.collect(),
        seen: instance.and_then(|i| Some(said(v, v.heard(i.text("node"))?, i))),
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

fn map(j: Json) -> Map<String, Json> {
    match j {
        Json::Object(m) => m,
        Json::Null | Json::Bool(_) | Json::Number(_) | Json::String(_) | Json::Array(_) => Map::new(),
    }
}

/// How the current generation ended, as the instance's row keeps it. `execution` is what tells the
/// node that its end is stored.
fn last_end(v: &View<'_>, instance: &Seen) -> Json {
    let Some((id, e)) = v.heard(instance.text("node")).and_then(|(node, _)| end_of(v, node, instance)) else { return Json::Null };
    let (how, n) = match e.exit {
        Ended::Code(c) => ("code", c.to_string()),
        Ended::Signal(s) => ("signal", s.to_string()),
        Ended::Lost => ("lost", "true".to_owned()),
    };
    let mut out = map(json!({
        "execution": id_text(id.0),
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

fn rows(v: &View<'_>, act: Act) -> Vec<DecisionRow> {
    let w = v.object;
    let [first, second] = v.fresh;
    let place = |id: Id, instance: Id, node: &str, generation: i64, reason: &str, backoff_ms: i64| DecisionRow::Insert {
        id,
        kind: "placement".to_owned(),
        name: format!("{}/0.{generation}", w.name),
        fields: map(json!({
            "workload": w.name, "instance": id_text(instance), "node": node, "generation": generation, "reason": reason, "backoff_ms": backoff_ms
        })),
    };
    if let Act::Place { node } = &act {
        // A node is an object of the root tenant and of no other.
        let Some(root) = v.node(node).map(|n| n.tenant) else { return Vec::new() };
        let instance = DecisionRow::Insert {
            id: first,
            kind: "instance".to_owned(),
            name: format!("{}/0", w.name),
            fields: map(json!({
                "workload": w.name, "generation": 1, "placement": id_text(second), "state": "placed", "node": node,
                "address": address::of_instance(root, first).to_string()
            })),
        };
        return vec![instance, place(second, first, node, 1, "first", 0)];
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
            ends("placement").chain([update(fields), place(first, i.id, i.text("node"), generation, reason, waited)]).collect()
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
        if v.object.kind != "workload" {
            return Answer::Nothing { why: format!("a {} is on no node in this release", v.object.kind) };
        }
        match instances::decide(&view(v), now.running) {
            Decided::Nothing(why) => Answer::Nothing { why },
            Decided::Blocked(why) => Answer::Blocked { why },
            Decided::Wait(until, why) => Answer::Wait { until, clock: Clock::Running, why },
            Decided::Do(act, reason) => {
                let read = |r: &Seen| Read { id: r.id, rev: r.rev };
                let reads = [v.object].into_iter().chain(v.its("instance")).chain(v.its("placement")).map(read).collect();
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
