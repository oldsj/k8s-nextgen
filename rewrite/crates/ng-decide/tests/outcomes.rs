//! What became of a revision is decided once, and nothing fails for what was not heard yet.

use ng_decide::budget::held_until;
use ng_decide::outcomes::*;
use ng_decide::times::Times;
use ng_decide::volumes;

const MIN: i64 = 60_000;

fn revision(rev: u64, row: Row) -> Revision {
    Revision { rev, changeset: format!("c{rev}"), made: MIN, row }
}

fn view(row: Row) -> View {
    let i = Instance { node: "one".into(), generation: 3, phase: Phase::Placed, current: true, ready_since: None, quiet: false };
    View { name: "page".into(), live: true, held: false, revisions: vec![revision(2, row)], instance: Some(i), open: None, started: 0 }
}

fn with(f: impl FnOnce(&mut View, &mut Instance)) -> View {
    let mut v = view(Row::Progressing);
    let mut i = v.instance.take().expect("one");
    f(&mut v, &mut i);
    v.instance = Some(i);
    v
}

fn asked(v: &View, running: i64) -> Answer {
    decide(v, running, &Times::shorter_by(1))
}

fn states(v: &View, running: i64) -> Vec<(u64, State)> {
    match asked(v, running) {
        Answer::Decide(all, _) => all.into_iter().map(|x| (x.rev, x.state)).collect(),
        other @ (Answer::Nothing(_) | Answer::Wait(..)) => panic!("{other:?}"),
    }
}

fn waits(v: &View, running: i64) -> Vec<i64> {
    match asked(v, running) {
        Answer::Wait(until, _) => until,
        other @ (Answer::Nothing(_) | Answer::Decide(..)) => panic!("{other:?}"),
    }
}

#[test]
fn a_revision_has_a_row_at_once_and_is_decided_once() {
    assert_eq!(states(&view(Row::None), MIN), [(2, State::Progressing)]);
    assert_eq!(waits(&view(Row::Progressing), MIN), [11 * MIN]);
    assert!(matches!(asked(&view(Row::Decided), 99 * MIN), Answer::Nothing(_)));
    let ready = with(|_, i| i.ready_since = Some(2 * MIN));
    assert_eq!(waits(&ready, 2 * MIN), [2 * MIN + 10_000, 11 * MIN]);
    assert_eq!(states(&ready, 2 * MIN + 10_000), [(2, State::Converged)]);
    // What is ready is another revision's.
    assert_eq!(waits(&with(|_, i| (i.ready_since, i.current) = (Some(0), false)), 2 * MIN), [11 * MIN]);
    assert_eq!(states(&with(|_, i| i.phase = Phase::Done), MIN), [(2, State::Converged)]);
}

#[test]
fn a_revision_that_another_replaced_says_which() {
    let mut v = view(Row::Progressing);
    v.revisions = vec![revision(1, Row::Progressing), revision(2, Row::None), revision(3, Row::Decided), revision(4, Row::None)];
    let by = |rev: u64| State::Superseded(format!("c{rev}"));
    assert_eq!(states(&v, MIN), [(1, by(2)), (2, by(3)), (4, State::Progressing)]);
}

#[test]
fn a_delete_converges_when_nothing_is_left() {
    let mut v = with(|v, i| (v.live, i.phase, i.ready_since) = (false, Phase::Stopped, Some(0)));
    assert_eq!(waits(&v, MIN), [11 * MIN]);
    assert_eq!(states(&v, 11 * MIN), [(2, State::Failed("not-stopped"))]);
    v.instance = None;
    assert_eq!(states(&v, MIN), [(2, State::Converged)]);
}

#[test]
fn a_hold_converges_when_its_instance_is_stopped() {
    assert_eq!(waits(&with(|v, i| (v.held, i.phase, i.ready_since) = (true, Phase::Stopped, Some(0))), MIN), [11 * MIN]);
    assert_eq!(states(&with(|v, i| (v.held, i.phase) = (true, Phase::Held)), MIN), [(2, State::Converged)]);
}

#[test]
fn a_failure_says_why_and_a_start_gives_every_node_time_to_be_heard() {
    let why = |v: &View| states(v, 11 * MIN)[0].1.clone();
    assert_eq!(why(&view(Row::Progressing)), State::Failed("not-ready"));
    assert_eq!(why(&with(|v, _| v.open = Some(("R0102".into(), "{}".into())))), State::Failed("diagnosed"));
    assert_eq!(why(&with(|_, i| i.quiet = true)), State::Failed("node-silent"));
    assert_eq!(why(&with(|_, i| i.current = false)), State::Failed("not-started"));
    assert_eq!(why(&with(|_, i| i.phase = Phase::Backoff)), State::Failed("ended"));
    assert_eq!(why(&View { instance: None, ..view(Row::Progressing) }), State::Failed("not-placed"));
    assert_eq!(waits(&View { started: 11 * MIN, ..view(Row::Progressing) }, 11 * MIN), [11 * MIN + 30_000]);
}

#[test]
fn a_budget_holds_a_loop_and_nothing_else() {
    let held = |past: &[i64], running| held_until(past, 3, 100, running);
    assert_eq!(held(&[], 0), None);
    assert_eq!(held(&[1, 2], 3), None);
    // Three at once: the next after a refill, and one for each refill from then on.
    assert_eq!(held(&[1, 2, 3], 4), Some(103));
    assert_eq!(held(&[1, 2, 3], 103), None);
    assert_eq!(held(&[2, 3, 103], 104), Some(203));
    // Three over a long time are no loop.
    assert_eq!(held(&[0, 290, 295], 299), Some(300));
    assert_eq!(held(&[0, 290, 295], 300), None);
}

#[test]
fn a_volume_is_what_its_node_says_of_it() {
    use volumes::{Act, Answer, Said, Until, View};
    let v = View { name: "data".into(), live: true, node: "one".into(), existing: false, aside: false, said: None, current: true };
    let of = |f: fn(&mut View)| {
        let mut v = v.clone();
        f(&mut v);
        match volumes::decide(&v) {
            Answer::Do(act, _) => Ok(act),
            Answer::Wait(until, _) => Err(Some(until)),
            Answer::Nothing(_) => Err(None),
        }
    };
    assert_eq!(of(|_| ()), Err(Some(Until::Node)));
    assert_eq!(of(|v| v.said = Some(Said::Nothing)), Err(None));
    assert_eq!(of(|v| v.said = Some(Said::Made)), Ok(Act::Exists));
    assert_eq!(of(|v| (v.said, v.existing) = (Some(Said::Made), true)), Err(None));
    assert_eq!(of(|v| (v.live, v.said, v.existing) = (false, Some(Said::Made), true)), Err(None));
    assert_eq!(of(|v| (v.live, v.said, v.existing) = (false, Some(Said::Aside), true)), Ok(Act::Aside));
    assert_eq!(of(|v| (v.live, v.said, v.current) = (false, Some(Said::Nothing), false)), Err(Some(Until::Applied)));
    assert_eq!(of(|v| (v.live, v.said) = (false, Some(Said::Nothing))), Ok(Act::Forget));
    assert_eq!(of(|v| (v.live, v.aside, v.said) = (false, true, Some(Said::Aside))), Err(None));
    assert_eq!(of(|v| (v.live, v.aside, v.said) = (false, true, Some(Said::Nothing))), Ok(Act::Forget));
}
