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

/// Which copies a restore keeps: every one of its tenant until it is over, and those of its own volumes
/// for a day more.
#[test]
fn a_restore_keeps_the_copies_that_it_may_need() {
    use volumes::{Kept, Restored, kept};
    let times = Times::shorter_by(1);
    let (day, week) = (86_400_000, 7 * 86_400_000);
    let of = |name: &str, whole| Restored { name: name.into(), whole };
    let at = |name: &str, running, restored: &[Restored]| kept(name, 100 + week, restored, running, &times);
    // The first of two is whole, and the other can still fail.
    let half = [of("data", true), of("files", false)];
    assert_eq!((at("data", 200, &half), at("other", 30 * week, &half)), (Some(Kept::Restore), Some(Kept::Restore)));
    let whole = [of("data", true), of("files", true)];
    assert_eq!((at("data", 200, &whole), at("data", 99 + day, &whole)), (Some(Kept::Until(100 + day)), Some(Kept::Until(100 + day))));
    assert_eq!((at("data", 100 + day, &whole), at("other", 200, &whole), at("data", 200, &[])), (None, None, None));
}

#[test]
fn a_volume_is_what_its_node_says_of_it() {
    use volumes::{Act, Answer, Kept, Said, State, Until, View};
    let v = View {
        name: "data".into(),
        live: true,
        node: "one".into(),
        removed: false,
        existing: true,
        state: State::Fixed,
        due_ms: 0,
        declared: 0,
        replaced: 0,
        said: None,
        scarce: false,
        first: false,
        kept: None,
    };
    let times = Times::shorter_by(1);
    let of = |f: &dyn Fn(&mut View)| {
        let mut v = v.clone();
        f(&mut v);
        match volumes::decide(&v, 1000, &times) {
            Answer::Do(act, _) => Ok(act),
            Answer::Wait(until, _) => Err(until),
            Answer::Nothing(_) => Err(Vec::new()),
        }
    };
    let nothing = || Err(Vec::new());
    assert_eq!(of(&|_| ()), Err(vec![Until::Node]));
    assert_eq!(of(&|v| (v.said, v.existing) = (Some(Said::Made), false)), Ok(Act::Exists));

    // Whatever the store holds, and whatever the time, silence decides nothing.
    for state in [State::Fixed, State::Aside, State::Removing, State::Lost] {
        for (live, existing) in [(true, true), (true, false), (false, true), (false, false)] {
            let silent = |v: &mut View| (v.live, v.existing, v.state, v.said, v.scarce, v.first, v.declared) = (live, existing, state, Some(Said::Nothing), true, true, 1);
            assert_eq!(of(&silent), nothing(), "{state:?} {live} {existing}");
        }
    }

    // Nor does it when the node was removed: the data is on its machine. A deleted one is forgotten.
    for state in [State::Fixed, State::Aside, State::Removing, State::Lost] {
        let removed = |live, said: Option<Said>| of(&|v| (v.removed, v.live, v.state, v.said, v.declared) = (true, live, state, said, 1));
        assert_eq!((removed(true, None), removed(true, Some(Said::Missing))), (nothing(), nothing()), "{state:?}");
        assert_eq!(removed(false, None), Ok(Act::Forget), "{state:?}");
    }

    // A deleted one: aside for 7 days, or until the group has under a tenth free and it is its turn.
    let week = 7 * 86_400_000;
    assert_eq!(of(&|v| (v.live, v.said) = (false, Some(Said::Made))), nothing());
    assert_eq!(of(&|v| (v.live, v.said) = (false, Some(Said::Aside))), Ok(Act::Aside { due_ms: 1000 + week }));
    let aside = |due_ms, scarce, first| of(&|v| (v.live, v.state, v.said, v.due_ms, v.scarce, v.first) = (false, State::Aside, Some(Said::Aside), due_ms, scarce, first));
    assert_eq!(aside(1001, false, true), Err(vec![Until::Time(1001)]));
    assert_eq!(aside(1000, false, false), Ok(Act::Remove));
    assert_eq!(aside(1001, true, true), Ok(Act::Remove));
    assert_eq!(aside(1001, true, false), Err(vec![Until::First, Until::Time(1001)]));
    assert_eq!(of(&|v| (v.live, v.state, v.said) = (false, State::Aside, Some(Said::Gone))), Ok(Act::Forget));
    assert_eq!(of(&|v| (v.live, v.state, v.said) = (false, State::Removing, Some(Said::Aside))), nothing());
    assert_eq!(of(&|v| (v.live, v.state, v.said) = (false, State::Removing, Some(Said::Made))), Ok(Act::Aside { due_ms: 1000 + week }));
    assert_eq!((volumes::scarce(90, 10), volumes::scarce(91, 9)), (false, true));

    // A restore in its tenant that is not over keeps it, whatever the time and the room. For a day after
    // that room does not end it, and its time does.
    let keeps = |due_ms, kept| of(&|v| (v.live, v.state, v.said, v.due_ms, v.scarce, v.first, v.kept) = (false, State::Aside, Some(Said::Aside), due_ms, true, true, kept));
    assert_eq!((keeps(1000, Some(Kept::Restore)), keeps(1001, Some(Kept::Restore))), (Err(vec![Until::Whole]), Err(vec![Until::Whole])));
    assert_eq!((keeps(2000, Some(Kept::Until(1500))), keeps(1000, Some(Kept::Until(1500)))), (Err(vec![Until::Time(1500), Until::Time(2000)]), Ok(Act::Remove)));

    // One that is lost is made anew only once that is acknowledged, and only that once.
    let lost = |said, declared| of(&|v| (v.state, v.said, v.declared) = (State::Lost, Some(said), declared));
    assert_eq!(of(&|v| v.said = Some(Said::Missing)), Ok(Act::Lost));
    assert_eq!((lost(Said::Missing, 0), lost(Said::Missing, 1), lost(Said::Made, 1)), (nothing(), Ok(Act::Anew), Ok(Act::Found)));
    assert_eq!(of(&|v| (v.said, v.declared) = (Some(Said::Made), 1)), Ok(Act::Found));
}
