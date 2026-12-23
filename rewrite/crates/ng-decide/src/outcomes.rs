//! controller:outcomes: what became of each revision of a workload, for the changeset that wrote it.
//! A revision gets its row the first time it is asked about, and the row is decided once: nothing
//! that comes later changes it. A delete is a revision too, the last.
//!
//! An outcome's texts are read by the tenant whose changeset it is, so what is stored is a word and
//! its figures, and never what another tenant or a node has.

use crate::times::Times;
use alloc::collections::BTreeMap;
use alloc::format;
use alloc::string::{String, ToString};
use alloc::vec::Vec;

/// A workload and what became of it so far, at one read point.
#[derive(Clone, Debug)]
pub struct View {
    pub name: String,
    /// False once it is deleted: its newest revision is that.
    pub live: bool,
    pub held: bool,
    /// Its revisions whose outcome is not decided, the oldest first, and those that wrote what is
    /// among them. The last is the newest there is.
    pub revisions: Vec<Revision>,
    pub instance: Option<Instance>,
    /// The diagnosis that is open: its code, and its facts as JSON.
    pub open: Option<(String, String)>,
    /// When the control plane started, on the running clock.
    pub started: i64,
}

#[derive(Clone, Debug)]
pub struct Revision {
    pub rev: u64,
    /// The changeset that wrote it.
    pub changeset: String,
    /// The running time of the entry that wrote it.
    pub made: i64,
    pub row: Row,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Row {
    /// It has none.
    None,
    Progressing,
    Decided,
}

/// An instance or a placement of the workload is still there.
#[derive(Clone, Debug)]
pub struct Instance {
    pub node: String,
    pub generation: i64,
    pub phase: Phase,
    /// Its generation runs what the newest revision declares.
    pub current: bool,
    /// Since when that generation answers on every port, on the running clock.
    pub ready_since: Option<i64>,
    /// Its node was heard since the control plane started, and is no longer, or never was.
    pub quiet: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Phase {
    Placed,
    Backoff,
    Done,
    /// Its node is asked for it no longer.
    Stopped,
    /// Its workload is held, and nothing of it is on its node.
    Held,
}

/// What a revision's row says.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Verdict {
    pub rev: u64,
    pub state: State,
    pub evidence: BTreeMap<String, String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum State {
    Progressing,
    Converged,
    /// With a word of [`REASONS`].
    Failed(&'static str),
    /// The changeset that wrote the next revision.
    Superseded(String),
}

/// Why a revision has not converged by its deadline.
pub const REASONS: [&str; 7] = [
    // A diagnosis is open. Its code and facts are the evidence.
    "diagnosed",
    // Its node is not heard.
    "node-silent",
    // It is deleted or held, and something of it is still on its node.
    "not-stopped",
    // It is on no node.
    "not-placed",
    // What runs is of an earlier revision.
    "not-started",
    // It ended, and its next generation is due.
    "ended",
    "not-ready",
];

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Answer {
    Nothing(String),
    /// Ask again at the first of these, on the running clock.
    Wait(Vec<i64>, String),
    Decide(Vec<Verdict>, String),
}

pub fn decide(v: &View, running: i64, times: &Times) -> Answer {
    let Some((newest, older)) = v.revisions.split_last() else {
        return Answer::Nothing(format!("{} has no revision that a changeset wrote", v.name));
    };
    let next = v.revisions.iter().skip(1);
    let mut verdicts: Vec<Verdict> = older
        .iter()
        .zip(next)
        .filter(|(r, _)| r.row != Row::Decided)
        .map(|(r, by)| Verdict { rev: r.rev, state: State::Superseded(by.changeset.clone()), evidence: BTreeMap::new() })
        .collect();
    let (now, waits) = if newest.row == Row::Decided { (None, Vec::new()) } else { judge(v, newest, running, times) };
    if let Some((state, evidence)) = now {
        verdicts.push(Verdict { rev: newest.rev, state, evidence });
    } else if newest.row == Row::None {
        verdicts.push(Verdict { rev: newest.rev, state: State::Progressing, evidence: BTreeMap::new() });
    }
    let said = |s: &State| match s {
        State::Progressing => "progressing",
        State::Converged => "converged",
        State::Failed(_) => "failed",
        State::Superseded(_) => "superseded",
    };
    if verdicts.is_empty() {
        return if waits.is_empty() {
            Answer::Nothing(format!("the outcome of revision {} of {} is decided, and never changes", newest.rev, v.name))
        } else {
            Answer::Wait(waits, format!("revision {} of {} is progressing", newest.rev, v.name))
        };
    }
    let all: Vec<String> = verdicts.iter().map(|x| format!("revision {} {}", x.rev, said(&x.state))).collect();
    Answer::Decide(verdicts, format!("{}: {}", v.name, all.join(", ")))
}

type Judged = (State, BTreeMap<String, String>);

fn facts(of: &[(&str, &dyn ToString)]) -> BTreeMap<String, String> {
    of.iter().map(|(name, value)| ((*name).to_string(), value.to_string())).collect()
}

/// What the newest revision has come to. None: nothing yet, and when to look again.
fn judge(v: &View, r: &Revision, running: i64, times: &Times) -> (Option<Judged>, Vec<i64>) {
    let i = v.instance.as_ref();
    let converged = |of: &[(&str, &dyn ToString)]| (Some((State::Converged, facts(of))), Vec::new());
    let mut waits = Vec::new();
    match i {
        None if !v.live => return converged(&[]),
        None if v.held => return converged(&[("hold", &"recovering")]),
        Some(i) if v.live && v.held && matches!(i.phase, Phase::Held | Phase::Done) => return converged(&[("hold", &"recovering")]),
        Some(i) if v.live && !v.held && i.current => match (i.phase, i.ready_since) {
            (Phase::Done, _) => return converged(&[("generation", &i.generation), ("exit", &0)]),
            (Phase::Placed, Some(since)) => {
                let settled = since.saturating_add(times.settle);
                if settled <= running {
                    return converged(&[("generation", &i.generation), ("ready_ms", &(running - since))]);
                }
                waits.push(settled);
            }
            (Phase::Placed | Phase::Backoff | Phase::Stopped | Phase::Held, _) => {}
        },
        Some(_) | None => {}
    }
    // After a start nothing fails before its node had the time to be heard.
    let deadline = r.made.saturating_add(times.progress_deadline).max(v.started.saturating_add(times.silent_after));
    if deadline > running {
        waits.push(deadline);
        return (None, waits);
    }
    let node = i.map(|i| ("node", i.node.clone()));
    let mut evidence: BTreeMap<String, String> = node.iter().map(|(name, node)| ((*name).to_string(), node.clone())).collect();
    let why = match (i, &v.open) {
        (_, Some((code, facts))) if v.live && !v.held => {
            evidence.insert("code".into(), code.clone());
            evidence.insert("facts".into(), facts.clone());
            "diagnosed"
        }
        (None, _) => "not-placed",
        (Some(i), _) if i.quiet => "node-silent",
        (Some(_), _) if !v.live || v.held => "not-stopped",
        (Some(i), _) if !i.current => "not-started",
        (Some(i), _) if i.phase == Phase::Backoff => "ended",
        (Some(_), _) => "not-ready",
    };
    (Some((State::Failed(why), evidence)), Vec::new())
}
