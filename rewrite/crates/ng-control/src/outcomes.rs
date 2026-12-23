//! controller:outcomes: what `ng_decide::outcomes` is given, and the rows of what it answers. A
//! revision's row is made here and not by admission, so a changeset writes only what it declares.

use crate::instances::{current as executions, phase};
use crate::{Answer, Clock, Controller, Decision, DecisionRow, Now, Seen, Until, View, fit, id_text};
use ng_admission::rev_text;
use ng_decide::copies::runs;
use ng_decide::instances::Phase;
use ng_decide::outcomes::{self, Answer as Decided, Instance, Phase as Is, Revision, Row, State, Verdict};
use ng_model::Read;
use ng_nodeproto::v1::{Phase as Doing, Readiness};
use serde_json::{Map, json};

pub(crate) struct Outcomes;

/// The most revisions one decision is about.
const AT_ONCE: usize = 100;
/// The outcomes an object keeps, of its newest revisions. An older one ends with the next that is
/// written, and is in the store's history from then on: every question about an object reads all
/// that is live about it.
const KEPT: usize = 50;

/// The revisions that have no outcome yet, the oldest first, as far as a changeset wrote them.
fn revisions(v: &View<'_>) -> Vec<Revision> {
    let w = v.object();
    let row = |rev: u64| match v.its("outcome").find(|o| o.text("target_rev") == rev_text(rev)).map(|o| o.text("state")) {
        None => Row::None,
        Some("progressing") => Row::Progressing,
        Some(_) => Row::Decided,
    };
    let mut out = Vec::new();
    v.history(w, |r| {
        let row = row(r.rev);
        // Of a decided one all that came before are decided too.
        if row != Row::Decided || out.is_empty() {
            out.extend(v.written(r.index).and_then(|by| Some(Revision { rev: r.rev, changeset: id_text(by.changeset?), made: by.running, row })));
        }
        row != Row::Decided && out.len() < AT_ONCE
    });
    out.reverse();
    out
}

fn instance(v: &View<'_>, now: Now) -> Option<Instance> {
    let (w, p) = (v.object(), v.its("placement").next());
    let Some(i) = v.its("instance").next() else {
        return p.map(|p| Instance { node: p.text("node").to_owned(), generation: p.int("generation"), phase: Is::Stopped, current: false, ready_since: None, quiet: false });
    };
    let said = v.said(i.id);
    let ready = said.into_iter().flat_map(|s| executions(s, i)).filter_map(|e| match &e.phase {
        Doing::Running { readiness: Readiness::Ready { for_ms }, .. } => Some(now.running.saturating_sub(i64::try_from(*for_ms).unwrap_or(i64::MAX))),
        Doing::Running { readiness: Readiness::NotReady { .. }, .. } | Doing::Fetching | Doing::Starting | Doing::Stopping | Doing::Ended | Doing::Failed(_) => None,
    });
    Some(Instance {
        node: i.text("node").to_owned(),
        generation: i.int("generation"),
        phase: match phase(i.text("state")) {
            Phase::Placed => Is::Placed,
            Phase::Backoff => Is::Backoff,
            Phase::Done => Is::Done,
            Phase::Stopped => Is::Stopped,
            Phase::Held => Is::Held,
        },
        current: p.is_some_and(|p| runs(&fit::facts(p, w), &fit::facts(w, p))),
        ready_since: ready.min(),
        quiet: said.is_none(),
    })
}

fn row(v: &View<'_>, revisions: &[Revision], n: u8, Verdict { rev, state, evidence }: Verdict) -> DecisionRow {
    let (state, more) = match state {
        State::Progressing => ("progressing", None),
        State::Converged => ("converged", None),
        State::Failed(why) => ("failed", Some(("reason", why.to_owned()))),
        State::Superseded(by) => ("superseded", Some(("superseded_by", by))),
    };
    let mut fields = Map::new();
    fields.insert("state".into(), state.into());
    fields.extend(more.map(|(name, value)| (name.to_owned(), value.into())));
    if !evidence.is_empty() {
        fields.insert("evidence".into(), json!(evidence));
    }
    let text = rev_text(rev);
    if let Some(o) = v.its("outcome").find(|o| o.text("target_rev") == text) {
        return DecisionRow::Update { id: o.id, prev: o.rev, fields };
    }
    let id = id_text(v.object().id);
    let changeset = revisions.iter().find(|r| r.rev == rev).map(|r| r.changeset.clone()).unwrap_or_default();
    fields.extend([("changeset", changeset), ("target", id.clone()), ("target_rev", text.clone())].map(|(name, value)| (name.to_owned(), value.into())));
    DecisionRow::Insert { id: v.fresh(n), kind: "outcome".to_owned(), name: format!("{id}/{text}"), about: None, fields }
}

/// The decided outcomes that are older than the newest that are kept.
fn old(v: &View<'_>) -> impl Iterator<Item = DecisionRow> {
    let mut all: Vec<&Seen> = v.its("outcome").collect();
    all.sort_by_key(|o| std::cmp::Reverse(o.index));
    let decided = |o: &&Seen| o.text("state") != "progressing";
    all.into_iter().skip(KEPT).filter(decided).take(AT_ONCE).map(|o| DecisionRow::End { id: o.id, prev: o.rev }).collect::<Vec<_>>().into_iter()
}

impl Controller for Outcomes {
    fn name(&self) -> &'static str {
        "outcomes"
    }

    fn decide(&self, v: &View<'_>, now: Now) -> Answer {
        let w = v.object();
        if w.kind != "workload" {
            return Answer::Nothing { why: format!("a {} is what its changeset made it as soon as that is committed", w.kind) };
        }
        let view = outcomes::View {
            name: w.name.clone(),
            live: w.live(),
            held: w.text("hold") == "recovering",
            revisions: revisions(v),
            instance: instance(v, now),
            // What is said of another revision says nothing of this one.
            open: v
                .its("diagnosis")
                .find(|d| d.text("state") == "open" && d.text("target_rev") == rev_text(w.rev))
                .map(|d| (d.text("code").to_owned(), d.value("facts").to_string())),
            started: v.started(),
        };
        match outcomes::decide(&view, now.running, v.times()) {
            Decided::Nothing(why) => Answer::Nothing { why },
            Decided::Wait(until, why) => Answer::Wait { until: until.into_iter().map(|at| Until::Time { at, clock: Clock::Running }).collect(), why },
            Decided::Decide(all, reason) => {
                let rows = all.into_iter().zip(0..).map(|(x, n)| row(v, &view.revisions, n, x)).chain(old(v)).collect();
                let reads = [w].into_iter().chain(v.its("instance")).chain(v.its("placement")).map(|r| Read { id: r.id, rev: r.rev }).collect();
                Answer::Write(Decision { reason, reads, rows })
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use ng_kinds::{Converges, seed};

    /// Every other kind converges at its commit, and has no row.
    #[test]
    fn a_workload_alone_converges_by_its_controller() {
        let seed = seed().expect("the seed");
        let by: Vec<&str> = seed.kinds.iter().filter(|k| k.def.converges == Converges::Controller).map(|k| k.name.as_str()).collect();
        assert_eq!(by, ["workload"]);
    }
}
