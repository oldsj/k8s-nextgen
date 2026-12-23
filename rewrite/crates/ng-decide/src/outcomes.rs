//! controller:outcomes, ported from the first build's `internal/controllers/outcomes.go`
//! (`reconcileOutcome` and what it calls: `convergeDelete`, `failDelete`, `progressing`,
//! `missing`, and the progress deadline), branch for branch and string for string, so that
//! `scripts/twin.sh` can hold the two to the same answers.
//!
//! What the Go function reads for itself is handed in here as values:
//!
//! - the store, as a [`View`]: the object, its revisions' changesets, the outcomes of those
//!   changesets, its instances with each one's placement already resolved, its diagnoses, and
//!   what holds it (admission's `Holds`, a read of referrers and belonging decisions);
//! - the node's report on the instance's readiness, as [`Observed`];
//! - the running clock, the last resume, the running time of the entry that made each outcome
//!   and the timing settings, as [`Times`] and [`OutcomeRow::made_ms`].
//!
//! What it does for itself is returned: the decisions, the due times, and whether it read the
//! readiness report (so that a new report invokes it again). A decision's request identity,
//! which Go makes with `ident.New()` from the wall clock and `crypto/rand`, is the runtime's.
//! So is forgetting a retired object's damping buckets, which Go does in the same call.
//!
//! Durations are nanoseconds in an `i64`, as Go's `time.Duration`, and their arithmetic wraps
//! as Go's does.

use alloc::collections::BTreeMap;
use alloc::format;
use alloc::string::{String, ToString};
use alloc::vec::Vec;
use core::fmt;

use crate::json;

const MS: i64 = 1_000_000;

/// The facts a placement copies from its workload's revision (`derive.Copies`), by name. With
/// [`ADDED`] it is the list `copies` of the kind `placement`, and a fact that is in neither
/// changes nothing that runs.
pub const COPIES: [&str; 12] = [
    "image",
    "command",
    "ports",
    "isolation",
    "lifecycle",
    "memory",
    "env",
    "mounts",
    "secrets",
    "secret_versions",
    "user",
    "files",
];

/// The facts that joined them since, each with the default its field came with, as JSON. A
/// placement made before has no copy, and its instance has run with that default: compared as
/// absent, the first start of a release would restart every instance there is. The value here
/// stays when the field's default moves later.
pub const ADDED: [(&str, &str); 2] = [("root_size", "268435456"), ("scratch", "[]")];

/// An object's state in the store.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum State {
    Live,
    Retiring,
    Retired,
}

/// A revision as the store numbers it, shown as `1.42`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Rev {
    pub generation: u32,
    pub n: u64,
}

impl fmt::Display for Rev {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}.{}", self.generation, self.n)
    }
}

/// One copied fact's value. A fact a side does not hold reads as absent.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Fact {
    Absent,
    Int(i64),
    Str(String),
    Json(String),
}

/// The object the controller is invoked for.
#[derive(Clone, Debug)]
pub struct Object {
    pub id: String,
    pub name: String,
    pub rev: Rev,
    /// The changeset that wrote the current revision; empty for none.
    pub changeset: String,
    pub state: State,
    /// Whether the object is a workload.
    pub workload: bool,
    /// A workload's hold field; empty when it holds no value.
    pub hold: String,
    /// A workload's copied facts, by name.
    pub facts: Vec<(String, Fact)>,
}

/// An outcome row, with the changeset it belongs to and the running time, in ms, of the entry
/// that made it.
#[derive(Clone, Debug)]
pub struct OutcomeRow {
    pub changeset: String,
    pub id: String,
    pub rev: Rev,
    pub target: String,
    pub state: String,
    pub target_rev: String,
    pub made_ms: i64,
}

/// An instance that belongs to the workload, with its placement's copied facts.
#[derive(Clone, Debug)]
pub struct Instance {
    pub id: String,
    pub name: String,
    pub state: State,
    pub generation: i64,
    /// The instance's own state field: placed, held, done, backoff, waiting, stopped.
    pub phase: String,
    pub node: String,
    pub placement: Vec<(String, Fact)>,
    /// From last_end; empty when it does not say.
    pub end_code: String,
    pub end_node: String,
    pub end_session: String,
}

/// A diagnosis that belongs to the workload.
#[derive(Clone, Debug)]
pub struct Diagnosis {
    pub id: String,
    pub state: String,
    pub code: String,
    pub target_rev: String,
    pub facts: Vec<(String, String)>,
}

/// One thing that holds a retiring object, as admission reads it.
#[derive(Clone, Debug)]
pub struct Hold {
    pub kind: String,
    pub name: String,
    pub id: String,
    pub tenant: String,
    pub state: String,
    pub through: String,
    pub why: String,
}

impl fmt::Display for Hold {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.through.is_empty() {
            return write!(f, "{} {}, {}", self.kind, self.name, self.why);
        }
        let tenant = if self.tenant.is_empty() { "" } else { " in " };
        write!(
            f,
            "{} {} {}{}{} ({}), through {}",
            self.kind, self.name, self.id, tenant, self.tenant, self.state, self.through
        )
    }
}

/// What the store shows, at the invocation's read point, of everything the function reads.
#[derive(Clone, Debug)]
pub struct View {
    pub object: Object,
    /// The changeset of each of the object's revisions, oldest first; empty for none.
    pub history: Vec<String>,
    /// The outcomes of the changesets above and of the current revision's, in the order the
    /// store lists each changeset's.
    pub outcomes: Vec<OutcomeRow>,
    /// The workload's instances, in the order the store lists them.
    pub instances: Vec<Instance>,
    pub diagnoses: Vec<Diagnosis>,
    pub holds: Vec<Hold>,
}

/// The node's report on the readiness of the instance's current generation.
#[derive(Clone, Debug, Default)]
pub struct Report {
    /// ready, not ready or unknown.
    pub state: String,
    /// Empty when no report was counted.
    pub node: String,
    pub session: (u32, u64, u64),
    pub seq: u64,
    pub ready_for_ms: i64,
}

impl Report {
    fn session(&self) -> String {
        format!("{}.{}.{}", self.session.0, self.session.1, self.session.2)
    }
}

#[derive(Clone, Debug)]
pub struct Observed {
    pub readiness: Report,
}

/// The timing settings the function reads, in ns.
#[derive(Clone, Copy, Debug)]
pub struct Timing {
    pub settle: i64,
    pub progress_deadline: i64,
    pub ping: i64,
    pub expiry: i64,
    pub reconnect_cap: i64,
}

impl Timing {
    /// No progress deadline passes within this long of a start or a resume.
    fn grace(&self) -> i64 {
        self.expiry.wrapping_add(self.reconnect_cap).wrapping_add(self.ping)
    }
}

/// The running clock's reading for this invocation and the last resume or start, in ns, with
/// the timing settings.
#[derive(Clone, Copy, Debug)]
pub struct Times {
    pub running: i64,
    pub resume: i64,
    pub timing: Timing,
}

/// A due time: the runtime invokes the controller for the object again at `at`, in running
/// time (ns), unless something it read changes first.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Wait {
    pub at: i64,
    pub kind: &'static str,
    pub field: &'static str,
    pub form: &'static str,
    pub reason: String,
}

/// An update of one outcome row, about the invoked object. `reason` and `evidence` are left
/// out of the row when `None`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Decision {
    pub outcome: String,
    pub prev: Rev,
    pub state: &'static str,
    pub reason: Option<String>,
    pub evidence: Option<BTreeMap<String, String>>,
    /// The decision's reason, as the log and explain show it.
    pub why: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Answer {
    /// Decisions to propose. A failure can carry the due time Go registered before it found
    /// the progress deadline past (`Some` only then); once the failure commits, the due time
    /// finds a decided outcome and nothing to do.
    Decide(Vec<Decision>, Option<Wait>),
    /// Nothing to do, and why.
    Nothing(String),
    /// Wait for the earliest of these due times, or a change to what was read.
    Wait(Vec<Wait>),
}

/// The function's whole result.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Said {
    pub answer: Answer,
    /// It read the node's readiness report: a new one invokes it again.
    pub read_readiness: bool,
}

fn said(answer: Answer, read_readiness: bool) -> Said {
    Said { answer, read_readiness }
}

fn nothing(why: String) -> Said {
    said(Answer::Nothing(why), false)
}

/// `secs` of the first build: a duration as seconds, shortest form, then " s".
pub fn secs(d: i64) -> String {
    let sec = d / 1_000_000_000;
    let nsec = d % 1_000_000_000;
    format!("{} s", sec as f64 + nsec as f64 / 1e9)
}

fn ev(pairs: &[(&str, String)]) -> BTreeMap<String, String> {
    pairs.iter().map(|(k, v)| (String::from(*k), v.clone())).collect()
}

/// controller:outcomes for one object: a workload, or a retiring or retired object of any kind.
pub fn decide(view: &View, observed: &Observed, times: &Times) -> Said {
    match view.object.state {
        State::Retired => converge_delete(view),
        State::Retiring => fail_delete(view, times),
        State::Live => live(view, observed, times),
    }
}

/// The progressing outcomes of the object's revisions, oldest first.
fn progressing(view: &View) -> Vec<&OutcomeRow> {
    let mut seen: Vec<&str> = Vec::new();
    let mut out = Vec::new();
    for cs in &view.history {
        if cs.is_empty() || seen.contains(&cs.as_str()) {
            continue;
        }
        seen.push(cs);
        for o in view.outcomes.iter().filter(|o| &o.changeset == cs) {
            if o.target == view.object.id && o.state == "progressing" {
                out.push(o);
            }
        }
    }
    out
}

fn converge_delete(view: &View) -> Said {
    let w = &view.object;
    let outs = progressing(view);
    if outs.is_empty() {
        return nothing(format!(
            "{} is retired, and no outcome of its changesets is still progressing",
            w.name
        ));
    }
    let ds = outs
        .iter()
        .map(|o| Decision {
            outcome: o.id.clone(),
            prev: o.rev,
            state: "converged",
            reason: None,
            evidence: None,
            why: format!("{}: retired; the tombstone is written", w.name),
        })
        .collect();
    said(Answer::Decide(ds, None), false)
}

/// The progress deadline: the later of the outcome's entry plus the progress deadline, and
/// the last resume plus the grace.
fn deadline(made_ms: i64, times: &Times) -> i64 {
    let mut d = made_ms.wrapping_mul(MS).wrapping_add(times.timing.progress_deadline);
    let g = times.resume.wrapping_add(times.timing.grace());
    if g > d {
        d = g;
    }
    d
}

/// Whether the deadline is still ahead of the running clock. The break of scripts/twin.sh
/// turns the strict comparison into one that also waits at the deadline itself.
fn ahead(deadline: i64, running: i64) -> bool {
    if cfg!(feature = "break-deadline") {
        deadline >= running
    } else {
        deadline > running
    }
}

fn fail_delete(view: &View, times: &Times) -> Said {
    let w = &view.object;
    let outs = progressing(view);
    let Some(out) = outs.last() else {
        return nothing(format!(
            "{} is retiring, and no outcome of its changesets is still progressing",
            w.name
        ));
    };
    let pd = times.timing.progress_deadline;
    let d = deadline(out.made_ms, times);
    if ahead(d, times.running) {
        let wait = Wait {
            at: d.wrapping_add(10 * MS),
            kind: "outcome",
            field: "",
            form: "entry",
            reason: format!(
                "{}: its delete fails if it is not retired within {}",
                w.name,
                secs(pd)
            ),
        };
        return said(Answer::Wait(alloc::vec![wait]), false);
    }
    if view.holds.is_empty() {
        return nothing(format!(
            "nothing holds {}: its tombstone is next, and that converges its delete's outcome",
            w.name
        ));
    }
    let mut held = hold_lines(&view.holds, 4).join("; ");
    if held.len() > 700 {
        // Go cuts at byte 700. Names are ASCII, so that is a character boundary; were it not,
        // Go would cut a character in two, and this cuts before it.
        let mut cut = 700;
        while !held.is_char_boundary(cut) {
            cut -= 1;
        }
        held.truncate(cut);
        held.push_str("...");
    }
    let reason = format!("not retired within {}; held by {}", secs(pd), held);
    let d = Decision {
        outcome: out.id.clone(),
        prev: out.rev,
        state: "failed",
        reason: Some(reason.clone()),
        evidence: Some(ev(&[("held_by", held)])),
        why: format!("{}: rev {} {}", w.name, out.target_rev, reason),
    };
    said(Answer::Decide(alloc::vec![d], None), false)
}

/// What holds an object, as lines for a person: at most `max`, then how many more.
fn hold_lines(hs: &[Hold], max: usize) -> Vec<String> {
    let mut out = Vec::new();
    for (i, h) in hs.iter().enumerate() {
        if i == max {
            out.push(format!("and {} more", hs.len() - max));
            break;
        }
        out.push(h.to_string());
    }
    out
}

fn fact<'a>(fs: &'a [(String, Fact)], name: &str) -> &'a Fact {
    fs.iter().find(|(n, _)| n == name).map_or(&Fact::Absent, |(_, f)| f)
}

/// `kinds.Equal`: absent equals only absent; then by int, by string, by the JSON's bytes.
fn equal(a: &Fact, b: &Fact) -> bool {
    match (a, b) {
        (Fact::Absent, Fact::Absent) => true,
        (Fact::Absent, Fact::Int(_) | Fact::Str(_) | Fact::Json(_))
        | (Fact::Int(_) | Fact::Str(_) | Fact::Json(_), Fact::Absent) => false,
        (Fact::Int(x), Fact::Int(y)) => x == y,
        (Fact::Int(_), Fact::Str(_) | Fact::Json(_)) | (Fact::Str(_) | Fact::Json(_), Fact::Int(_)) => false,
        (Fact::Str(x), Fact::Str(y)) => x == y,
        (Fact::Str(_), Fact::Json(_)) | (Fact::Json(_), Fact::Str(_)) => false,
        (Fact::Json(x), Fact::Json(y)) => x == y,
    }
}

/// `derive.Runs`: a placement runs a revision when every copied fact equals the revision's.
pub fn runs(placement: &[(String, Fact)], revision: &[(String, Fact)]) -> bool {
    let added = |facts, name, before: &str| match fact(facts, name) {
        Fact::Absent => Fact::Json(before.to_string()),
        held @ (Fact::Int(_) | Fact::Str(_) | Fact::Json(_)) => held.clone(),
    };
    COPIES.iter().all(|name| equal(fact(placement, name), fact(revision, name)))
        && ADDED.iter().all(|(name, before)| equal(&added(placement, name, before), &added(revision, name, before)))
}

fn live(view: &View, observed: &Observed, times: &Times) -> Said {
    let w = &view.object;
    let t = &times.timing;
    if !w.workload {
        return nothing(format!(
            "{} is live and is not a workload: its outcome converged when its changeset committed",
            w.name
        ));
    }
    let current = if w.changeset.is_empty() {
        None
    } else {
        view.outcomes.iter().find(|o| o.changeset == w.changeset && o.target == w.id)
    };
    let Some(out) = current else {
        return nothing(format!("revision {} of {} has no outcome", w.rev, w.name));
    };
    if out.state != "progressing" {
        return nothing(format!(
            "the outcome of revision {} of {} is {}, and a decided outcome never changes",
            out.target_rev, w.name, out.state
        ));
    }
    let inst = view.instances.iter().find(|i| i.state != State::Retired);
    let held = !w.hold.is_empty() && w.hold != "none";
    if held {
        let st = inst.map_or("", |i| i.phase.as_str());
        if inst.is_none() || st == "held" || st == "done" {
            let what = match inst {
                None => String::from("none was placed"),
                Some(i) => format!("instance {} is {} at generation {} on {}", i.name, st, i.generation, i.node),
            };
            let d = Decision {
                outcome: out.id.clone(),
                prev: out.rev,
                state: "converged",
                reason: None,
                evidence: Some(ev(&[("hold", w.hold.clone()), ("instance", what.clone())])),
                why: format!("{}: held ({}); {}", w.name, w.hold, what),
            };
            return said(Answer::Decide(alloc::vec![d], None), false);
        }
    }

    let none = Report::default();
    let mut h = &none;
    let mut current = 0;
    let mut started = false;
    let mut report_due = None;
    if let Some(i) = inst {
        current = i.generation;
        h = &observed.readiness;
        started = runs(&i.placement, &w.facts);
        if i.phase == "done" && started && !held {
            let d = Decision {
                outcome: out.id.clone(),
                prev: out.rev,
                state: "converged",
                reason: None,
                evidence: Some(ev(&[
                    ("finished", format!("exit {}", i.end_code)),
                    ("node", i.end_node.clone()),
                    ("session", i.end_session.clone()),
                    ("done_generation", current.to_string()),
                ])),
                why: format!(
                    "{}: the job finished at generation {} on {} (exit {})",
                    w.name, current, i.end_node, i.end_code
                ),
            };
            return said(Answer::Decide(alloc::vec![d], None), true);
        }
        let running = i.phase == "placed" && started && !held;
        let ready_for = h.ready_for_ms.wrapping_mul(MS);
        if running && h.state == "ready" && ready_for < t.settle {
            report_due = Some(Wait {
                at: times
                    .running
                    .wrapping_add(t.settle.wrapping_sub(ready_for))
                    .wrapping_add(t.ping)
                    .wrapping_add(20 * MS),
                kind: "outcome",
                field: "state",
                form: "report",
                reason: format!(
                    "{}: converges once generation {} has been ready for {}",
                    w.name,
                    current,
                    secs(t.settle)
                ),
            });
        }
        if running && h.state == "ready" && ready_for >= t.settle {
            let d = Decision {
                outcome: out.id.clone(),
                prev: out.rev,
                state: "converged",
                reason: None,
                evidence: Some(ev(&[
                    ("node", h.node.clone()),
                    ("session", h.session()),
                    ("seq", h.seq.to_string()),
                    ("generation", current.to_string()),
                    ("ready_for_ms", h.ready_for_ms.to_string()),
                ])),
                why: format!(
                    "{}: ready for {} at generation {} on {} (session {}, report {})",
                    w.name,
                    secs(ready_for),
                    current,
                    h.node,
                    h.session(),
                    h.seq
                ),
            };
            return said(Answer::Decide(alloc::vec![d], None), true);
        }
    }
    let read = inst.is_some();

    let d = deadline(out.made_ms, times);
    if ahead(d, times.running) {
        let mut waits: Vec<Wait> = report_due.into_iter().collect();
        waits.push(Wait {
            at: d.wrapping_add(10 * MS),
            kind: "outcome",
            field: "",
            form: "entry",
            reason: format!(
                "{}: rev {} fails if not converged within {}",
                w.name,
                out.target_rev,
                secs(t.progress_deadline)
            ),
        });
        return said(Answer::Wait(waits), read);
    }

    let mut reason = format!("not converged within {}", secs(t.progress_deadline));
    let mut evidence = BTreeMap::new();
    // An open diagnosis is copied only when it is about this outcome's revision.
    let open = view.diagnoses.iter().filter(|d| d.state == "open").max_by(|a, b| a.id.cmp(&b.id));
    match open {
        Some(dg) if dg.target_rev == out.target_rev => {
            reason.push_str("; error[");
            reason.push_str(&dg.code);
            reason.push(']');
            evidence.insert(String::from("diagnosis"), dg.id.clone());
            evidence.insert(String::from("code"), dg.code.clone());
            let facts: BTreeMap<String, String> = dg.facts.iter().cloned().collect();
            let mut text = String::new();
            json::map(&facts, &mut text);
            evidence.insert(String::from("facts"), text);
        }
        Some(_) | None if inst.is_some() && !started => {
            let m = format!(
                "no generation of revision {} was started: generation {} runs an earlier revision",
                out.target_rev, current
            );
            reason.push_str("; ");
            reason.push_str(&m);
            evidence.insert(String::from("missing"), m);
        }
        Some(_) | None => {
            let m = if held {
                format!(
                    "the workload is held, and node {} has not reported the stop of generation {}",
                    inst.map_or("", |i| i.node.as_str()),
                    current
                )
            } else {
                missing(inst, current, h)
            };
            reason.push_str("; ");
            reason.push_str(&m);
            evidence.insert(String::from("missing"), m);
        }
    }
    let d = Decision {
        outcome: out.id.clone(),
        prev: out.rev,
        state: "failed",
        reason: Some(reason.clone()),
        evidence: Some(evidence),
        why: format!("{}: rev {} {}", w.name, out.target_rev, reason),
    };
    said(Answer::Decide(alloc::vec![d], report_due), read)
}

/// What evidence a failed outcome lacked, when no diagnosis was open.
fn missing(inst: Option<&Instance>, generation: i64, h: &Report) -> String {
    let Some(i) = inst else {
        return String::from("no instance placed: waiting for a node with a session");
    };
    if i.phase == "backoff" {
        format!("generation {generation} ended; waiting to restart")
    } else if i.phase == "waiting" {
        format!("generation {generation} lost its node; waiting for a node with a session")
    } else if h.node.is_empty() {
        format!("no counted report about generation {generation}")
    } else if h.state == "unknown" {
        format!("no counted report since session {} seq {}", h.session(), h.seq)
    } else if h.state == "ready" {
        format!(
            "ready for {} at generation {}, less than the settle time",
            secs(h.ready_for_ms.wrapping_mul(MS)),
            generation
        )
    } else {
        format!("generation {} not ready (session {} seq {})", generation, h.session(), h.seq)
    }
}
