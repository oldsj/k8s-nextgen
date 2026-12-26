//! controller:diagnoses: what `ng_decide::diagnoses` is given, and the rows of what it answers. A
//! workload has one row for each code, which opens and ends; its history has each time.
//!
//! The words that facts are made of are here, each a closed list: what a node reports comes to one
//! of them, with its figures. What a tool said of the workload is in a fact of its own.

use crate::instances::{current, phase, room};
use crate::{Answer, Clock, Controller, Decision, DecisionRow, NodeState, Now, Seen, Until, View, fit, id_text};
use ng_admission::rev_text;
use ng_decide::copies::runs;
use ng_decide::diagnoses::{self, Answer as Decided, At, Callee, Ended, Link, Nowhere, Open, Phase as Is, Placed, Removed, Running, Seen as Said, Until as Ends, asks_removed};
use ng_decide::instances::{self, On, Phase};
use ng_model::{Hash, Id, Index, Read};
use ng_nodeproto::v1::{Answers, ExecState, Fault, ImageForm, Phase as Doing, Readiness, Reason, Room, Tool};
use serde_json::{Map, Value as Json, json};

pub(crate) struct Diagnoses;

type Facts = Vec<(&'static str, String)>;

/// Why an image could not be had, in words of a closed list.
fn image_form(what: ImageForm) -> &'static str {
    match what {
        ImageForm::Manifest => "manifest",
        ImageForm::Config => "config",
        ImageForm::Layer => "layer",
        ImageForm::Platform => "platform",
        ImageForm::Size => "size",
    }
}

fn tool_name(tool: Tool) -> &'static str {
    match tool {
        Tool::Runsc => "runsc",
        Tool::Ip => "ip",
        Tool::Nft => "nft",
        Tool::Lvm => "lvm",
        Tool::MkfsErofs => "mkfs.erofs",
        Tool::MkfsExt4 => "mkfs.ext4",
        Tool::Mount => "mount",
        Tool::Restic => "restic",
        Tool::Fsfreeze => "fsfreeze",
    }
}

fn digest(h: &Hash) -> String {
    let hex: String = h.0.iter().map(|b| format!("{b:02x}")).collect();
    format!("sha256:{hex}")
}

/// Why a node cannot give a volume to an instance, in the words that R0112 has for it.
pub fn volume_reason(of: &Reason) -> &'static str {
    match of {
        Reason::VolumeMissing { .. } => "missing",
        Reason::VolumeForeign { .. } => "foreign",
        Reason::VolumeNoRoom { .. } => "no-room",
        Reason::VolumeHeld { .. } => "held",
        Reason::VolumeFailed { .. } => "failed",
        Reason::Tool { .. } => "tool-failed",
        Reason::ImageNotFound
        | Reason::ImageAuth
        | Reason::ImageUnreachable
        | Reason::ImageDigest { .. }
        | Reason::ImageForm { .. }
        | Reason::NoRoom { .. }
        | Reason::UserRange { .. }
        | Reason::UserUnknown
        | Reason::SecretMissing { .. }
        | Reason::FileDigest { .. }
        | Reason::PathToPeer { .. }
        | Reason::AddressMissing { .. }
        | Reason::PortTaken { .. }
        | Reason::ProviderRefused
        | Reason::ProviderUnreachable
        | Reason::NotDelivered
        | Reason::TargetUnreachable
        | Reason::TargetRefused
        | Reason::HistoryGone { .. }
        | Reason::SnapshotFull { .. }
        | Reason::NotFrozen
        | Reason::Cut
        | Reason::Unreadable { .. }
        | Reason::CheckFailed { .. }
        | Reason::TimeOver
        | Reason::Internal => "internal",
    }
}

/// The code of a start that failed, and its facts. Of what a node has free nothing is said: the
/// others on it make that figure. Whoever reads the tenant reads the row. So the words that came
/// beside the reason are in it only where they are about what the workload declares, or are what its
/// sandbox printed. All others name what is the node's, such as its volume group and its folders:
/// they are in the agent's log, and in what the root is told of the instance.
fn failed(v: &View<'_>, node: &str, fault: &Fault) -> Said {
    let w = v.object();
    let (none, words) = (Vec::new, || fault.detail.as_ref().map(|d| ("error", d.to_string())));
    let image = |reason: &str, more: Facts| ("R0101", [("image", w.text("image").to_owned()), ("reason", reason.to_owned())].into_iter().chain(more).chain(words()).collect::<Facts>());
    let nodes = |reason: &str, more: Facts| ("R0109", [("reason", reason.to_owned())].into_iter().chain(more).collect::<Facts>());
    let start = |reason: &str, more: Facts| nodes(reason, more.into_iter().chain(words()).collect());
    let volume = |id: Id, more: Facts| {
        let name = v.all("volume").iter().find(|x| x.id == id).map_or_else(|| id_text(id), |x| x.name.clone());
        ("R0112", [("reason", volume_reason(&fault.reason).to_owned()), ("volume", name), ("node", node.to_owned())].into_iter().chain(more).collect::<Facts>())
    };
    let (code, facts) = match &fault.reason {
        Reason::ImageNotFound => image("not-found", none()),
        Reason::ImageAuth => image("not-allowed", none()),
        Reason::ImageUnreachable => image("unreachable", none()),
        Reason::ImageDigest { want, got } => image("other-digest", vec![("want", digest(want)), ("got", digest(got))]),
        Reason::ImageForm { what } => image("other-form", vec![("part", image_form(*what).to_owned())]),
        Reason::NoRoom { of, need, free: _ } => {
            let of = match of {
                Room::Memory => "no-room-in-memory",
                Room::Disk => "no-room-on-disk",
            };
            nodes(of, vec![("need", need.to_string())])
        }
        Reason::UserRange { uid } => nodes("user-past-range", vec![("uid", uid.to_string())]),
        Reason::UserUnknown => start("user-not-in-image", none()),
        Reason::VolumeNoRoom { volume: id, need, free: _ } => volume(*id, vec![("size", need.to_string())]),
        Reason::VolumeMissing { volume: id } | Reason::VolumeForeign { volume: id } | Reason::VolumeHeld { volume: id } | Reason::VolumeFailed { volume: id } => volume(*id, none()),
        Reason::SecretMissing { .. } => start("secret-missing", none()),
        Reason::FileDigest { path } => ("R0114", [("path", path.clone()), ("node", node.to_owned()), ("reason", "other-digest".to_owned())].into_iter().chain(words()).collect()),
        Reason::PathToPeer { .. } => nodes("no-path-to-a-node", none()),
        Reason::Tool { tool, exit } => {
            let ended = vec![("tool", tool_name(*tool).to_owned()), ("exit", exit.to_string())];
            match tool {
                Tool::Runsc => start("tool-failed", ended),
                Tool::Ip | Tool::Nft | Tool::Lvm | Tool::MkfsErofs | Tool::MkfsExt4 | Tool::Mount | Tool::Restic | Tool::Fsfreeze => nodes("tool-failed", ended),
            }
        }
        // Of a gateway or a sign-in, and never of an instance.
        Reason::AddressMissing { .. } | Reason::PortTaken { .. } | Reason::ProviderRefused | Reason::ProviderUnreachable | Reason::Internal => nodes("internal", none()),
        // No execution fails for what a run of backups or a restore comes to.
        Reason::NotDelivered
        | Reason::TargetUnreachable
        | Reason::TargetRefused
        | Reason::HistoryGone { .. }
        | Reason::SnapshotFull { .. }
        | Reason::NotFrozen
        | Reason::Cut
        | Reason::Unreadable { .. }
        | Reason::CheckFailed { .. }
        | Reason::TimeOver => nodes("internal", none()),
    };
    Said::Failed { code, facts }
}

/// The last execution of an instance's current generation, as its node has it. None: the node has
/// none that has not ended, or is not heard.
fn execution<'a>(v: &'a View<'_>, i: &'a Seen) -> Option<&'a ExecState> {
    current(v.said(i.id)?, i).next_back()
}

fn said(v: &View<'_>, i: &Seen, now: Now) -> Said {
    let Some(e) = execution(v, i) else { return Said::Nothing };
    match &e.phase {
        Doing::Failed(fault) => failed(v, i.text("node"), fault),
        Doing::Running { readiness, memory } => {
            let kept = v.said(i.id).and_then(|s| s.kept.get(&e.id));
            let ports = match readiness {
                Readiness::Ready { .. } => &[][..],
                Readiness::NotReady { ports } => ports.as_slice(),
            };
            Said::Running(Running {
                since: kept.and_then(|k| k.runs_since).unwrap_or(now.running),
                ready: kept.and_then(|k| k.ready_since),
                silent: ports.iter().map(|p| i64::from(p.port.get())).collect(),
                ipv4_only: ports.iter().filter(|p| p.answers == Answers::OnlyIpv4).map(|p| i64::from(p.port.get())).collect(),
                killed: i64::from(memory.killed),
                killed_at: kept.and_then(|k| k.killed_at),
                heard_first: kept.map_or(now.running, |k| k.first),
            })
        }
        Doing::Fetching | Doing::Starting | Doing::Stopping | Doing::Ended => Said::Nothing,
    }
}

/// How the current generation ended last, once that is stored.
fn ended(i: &Seen) -> Option<Ended> {
    let end = i.value("last_end");
    let number = |name: &str| end[name].as_str().and_then(|s| s.parse::<i64>().ok());
    (number("generation") == Some(i.int("generation"))).then(|| Ended {
        code: number("code").or_else(|| number("signal").map(|s| 128 + s)),
        ran_ms: number("ran_ms").unwrap_or(0),
        was_ready: end["was_ready"] == "true",
        ready_ms: number("ready_ms"),
        out_of_memory: end["out_of_memory"] == "true",
        process_limit: end["process_limit"] == "true",
    })
}

/// Whether a node is heard, and since when it is not. One that was not heard yet has been quiet
/// since the control plane started, as far as is known.
fn link(v: &View<'_>, node: &On, now: Now) -> Link {
    let quiet = |since: i64| Link::Quiet { since, wall: now.wall.saturating_sub(now.running.saturating_sub(since)) };
    match v.state(Id(node.id)) {
        NodeState::Gone => Link::Gone,
        NodeState::Heard { .. } => Link::Heard,
        NodeState::Silent { since } => quiet(since),
        NodeState::NotYet => quiet(v.started()),
    }
}

/// Where the workload is, or why it is nowhere.
fn at(v: &View<'_>, now: Now) -> At {
    let w = v.object();
    let Some(i) = v.its("instance").next().filter(|i| i.text("state") != "waiting") else {
        let of = instances::View {
            name: w.name.clone(),
            live: w.live(),
            held: false,
            facts: Vec::new(),
            memory: w.int("memory"),
            volumes: fit::volumes(v, |_, _| false),
            instance: None,
            nodes: fit::nodes(v, |_| None),
        };
        let need = of.need();
        let class = of.nodes.iter().all(|n| !n.runs_class).then(|| w.text("isolation").to_owned());
        // What it asks for is named once for each node that lacks it.
        let of_first = of.nodes.first().map(|n| n.lacks.clone()).unwrap_or_default();
        let lacks = of_first.into_iter().filter(|what| of.nodes.iter().all(|n| n.lacks.contains(what)));
        let pinned: Vec<_> = of.volumes.iter().filter_map(|x| Some((x.name.clone(), x.node.clone()?))).map(|(volume, node)| { let is = link(v, &node, now); (volume, node, is) }).collect();
        let away = pinned.iter().find(|(.., link)| *link != Link::Heard).or(pinned.first()).cloned();
        return At::Nowhere(Nowhere {
            memory: of.memory,
            need: need.memory,
            volumes: need.volumes,
            lacks: lacks.chain(class.filter(|_| !of.nodes.is_empty())).chain(of.is_apart().then(|| instances::PATH.to_owned())).collect(),
            pinned: away,
            nodes: of.nodes.iter().map(|n| n.id).collect(),
            fits: of.fits().map(|n| On { id: n.id, name: n.name.clone() }).map(|on| { let is = link(v, &on, now); (on, is) }).collect(),
        });
    };
    let p = v.its("placement").next();
    let on = fit::on(v, i);
    At::Placed(Placed {
        link: link(v, &on, now),
        node: on,
        phase: match phase(i.text("state")) {
            Phase::Placed => Is::Placed,
            Phase::Backoff => Is::Backoff,
            Phase::Done => Is::Done,
            Phase::Stopped | Phase::Held | Phase::Waiting => Is::Stopped,
        },
        current: p.is_some_and(|p| runs(&fit::placed(v, p), &fit::declared(v, p))),
        end: ended(i),
        seen: said(v, i, now),
        mounts: w.value("mounts").as_array().is_some_and(|m| !m.is_empty()),
    })
}

/// Since when the workload is held, by the wall clock, and by whom.
fn held(v: &View<'_>) -> Option<(i64, String)> {
    let w = v.object();
    if !holds(w) {
        return None;
    }
    let mut since = w.index;
    v.history(w, |r| {
        let held = holds(&r);
        if held {
            since = r.index;
        }
        held
    });
    v.written(since).map(|by| (by.wall, by.by))
}

pub(crate) fn holds(w: &Seen) -> bool {
    w.text("hold") == "recovering"
}

fn calls(w: &Seen) -> Vec<&str> {
    w.value("calls").as_array().into_iter().flatten().filter_map(Json::as_str).collect()
}

/// The workloads it calls, in the order declared, each as far as it may be told of it.
fn callees(v: &View<'_>) -> Vec<Callee> {
    let w = v.object();
    let callee = |c: &Seen| {
        let of = |kind| v.all(kind).iter().filter(|r| r.target == Some(c.id));
        let ready = of("instance").next().and_then(|i| {
            // A job that is done answers nobody, and need not.
            let said = v.said(i.id).filter(|_| i.text("state") != "done")?;
            Some(current(said, i).any(|e| matches!(e.phase, Doing::Running { readiness: Readiness::Ready { .. }, .. })))
        });
        Callee {
            name: c.name.clone(),
            id: id_text(c.id),
            ready,
            code: of("diagnosis").find(|d| d.text("state") == "open").map(|d| d.text("code").to_owned()).filter(|_| c.tenant == w.tenant),
            calls_back: calls(c).contains(&w.name.as_str()),
        }
    };
    let order = calls(w);
    let mut all: Vec<&Seen> = v.all("workload").iter().collect();
    all.sort_by_key(|c| order.iter().position(|name| *name == c.name));
    all.into_iter().map(callee).collect()
}

/// The call that a changeset took out of the workload since its last generation that worked was
/// placed, and the workload it named, where that stands: the newest such.
fn removed(v: &View<'_>) -> (Removed, Option<Id>) {
    let (w, i) = (v.object(), v.its("instance").next());
    let worked = i.and_then(|i| Some((i, i.value("ready_generation").as_i64()?))).and_then(|(i, generation)| {
        let mut placed = None;
        v.history(i, |r| {
            if r.int("generation") == generation {
                placed = Some(r.index);
            }
            r.int("generation") >= generation
        });
        placed
    });
    let since = worked.unwrap_or(Index(0));
    let is: Vec<String> = calls(w).into_iter().map(str::to_owned).collect();
    let (mut later, mut gone): (Option<Seen>, Vec<(String, Index)>) = (None, Vec::new());
    v.history(w, |r| {
        if let Some(l) = &later {
            let new = |name: &&str| !calls(l).contains(name) && !gone.iter().any(|(n, _)| n == name);
            let went: Vec<_> = calls(&r).into_iter().filter(new).map(|name| (name.to_owned(), l.index)).collect();
            gone.extend(went);
        }
        let more = r.index > since;
        later = Some(r);
        more
    });
    let mut out = Removed::No;
    for (name, at) in gone.into_iter().filter(|(_, at)| *at > since) {
        let other = if is.contains(&name) { None } else { v.sibling(&name, at) };
        if let Some((other, by)) = other.zip(v.written(at)) {
            let changeset = by.changeset.map(id_text).unwrap_or_default();
            return (Removed::Stands { other: name, changeset, by: by.by, at: by.wall }, Some(other));
        }
        out = Removed::Lifted;
    }
    (out, None)
}

impl Controller for Diagnoses {
    fn name(&self) -> &'static str {
        "diagnoses"
    }

    fn decide(&self, v: &View<'_>, now: Now) -> Answer {
        let w = v.object();
        let (i, p) = (v.its("instance").next(), v.its("placement").next());
        let open = v.its("diagnosis").find(|d| d.text("state") == "open");
        let rev = p.map_or_else(|| rev_text(w.rev), |p| p.text("workload_rev").to_owned());
        let full = v.its("diagnosis").filter(|d| d.text("target_rev") == rev).map(|d| d.int("full_ms")).max().unwrap_or(0);
        let mut view = diagnoses::View {
            name: w.name.clone(),
            live: w.live(),
            rev,
            job: p.is_some_and(|p| p.text("lifecycle") == "job"),
            memory: p.map_or(0, |p| p.int("memory")),
            sandbox: p.map_or(0, |p| p.int("limit").saturating_sub(p.int("memory"))),
            ready_within: v.times().of(w.int("ready_within")),
            ready_within_ms: w.int("ready_within"),
            ports: w.value("ports").as_array().into_iter().flatten().filter_map(|p| p["port"].as_i64()).collect(),
            held: held(v),
            open: open.map(|d| Open { code: d.text("code").to_owned(), rev: d.text("target_rev").to_owned(), removed: !d.value("facts")["removed"].is_null(), lacks: d.value("facts")["lacks"].as_str().map(str::to_owned) }),
            full,
            at: at(v, now),
            calls: callees(v),
            removed: None,
        };
        let mut other = None;
        if asks_removed(&view, now.running, v.times()) {
            let (what, id) = removed(v);
            (view.removed, other) = (Some(what), id);
        }

        let row = |code: &str| v.its("diagnosis").find(|d| d.text("code") == code);
        let ends = |reason: &str, full: i64| {
            let fields = object(json!({"state": "ended", "end_reason": reason, "full_ms": full}));
            open.map(|d| DecisionRow::Update { id: d.id, prev: d.rev, fields })
        };
        let opens = |code: &str, facts, full: i64| {
            let mut fields = object(json!({"target_rev": view.rev, "state": "open", "facts": facts, "full_ms": full}));
            fields.insert("instance".into(), i.map_or(Json::Null, |i| id_text(i.id).into()));
            fields.insert("generation".into(), i.map_or(Json::Null, |i| i.value("generation").clone()));
            match row(code) {
                Some(d) => {
                    fields.insert("end_reason".into(), Json::Null);
                    DecisionRow::Update { id: d.id, prev: d.rev, fields }
                }
                None => {
                    fields.insert("target".into(), id_text(w.id).into());
                    fields.insert("code".into(), code.into());
                    fields.retain(|_, value| !value.is_null());
                    DecisionRow::Insert { id: v.fresh(0), kind: "diagnosis".to_owned(), name: format!("{}/{}", w.name, code.to_lowercase()), about: None, fields }
                }
            }
        };
        let (rows, reason): (Vec<DecisionRow>, String) = match diagnoses::decide(&view, now.running, v.times()) {
            Decided::Nothing(why) => return waits(Vec::new(), other, why),
            Decided::Wait(until, why) => return waits(until, other, why),
            Decided::Open { code, facts, full, why } => (vec![opens(code, facts, full)], why),
            // Of the same code at another revision there is one row, which opens again.
            Decided::Replace { code, facts, full, why } => {
                let was = ends("replaced", full).filter(|_| open.is_some_and(|d| d.text("code") != code));
                (was.into_iter().chain([opens(code, facts, full)]).collect(), why)
            }
            Decided::End { reason, full, why } => (ends(reason, full).into_iter().collect(), why),
            Decided::Forget(why) => (v.its("diagnosis").map(|d| DecisionRow::End { id: d.id, prev: d.rev }).collect(), why),
        };
        if rows.is_empty() {
            return Answer::Nothing { why: reason };
        }
        let reads = [w].into_iter().chain(i).chain(v.its("diagnosis")).map(|r| Read { id: r.id, rev: r.rev }).collect();
        Answer::Write(Decision { reason, reads, rows, own: Vec::new() })
    }
}

/// `other` is what a call that was removed led to. No declared read leads there, so its row ends
/// the wait.
fn waits(until: Vec<Ends>, other: Option<Id>, why: String) -> Answer {
    let known = |end| {
        Some(match end {
            Ends::Time(at) => Until::Time { at, clock: Clock::Running },
            Ends::Node(id) => Until::Node(Id(id)),
            Ends::Room(need) => room(need),
        })
    };
    let until: Vec<Until> = until.into_iter().filter_map(known).chain(other.map(Until::Row)).collect();
    if until.is_empty() { Answer::Nothing { why } } else { Answer::Wait { until, why } }
}

fn object(j: Json) -> Map<String, Json> {
    if let Json::Object(m) = j { m } else { Map::new() }
}
