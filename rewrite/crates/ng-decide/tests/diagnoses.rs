//! One diagnosis is open at a time. Each row is one cause and the one code it comes to.

use ng_decide::diagnoses::*;
use ng_decide::instances::{Need, On};
use ng_decide::times::Times;
use std::collections::BTreeMap;

const MIN: i64 = 60_000;

fn running(ready: Option<i64>) -> Seen {
    Seen::Running(Running { since: 0, ready, silent: vec![80], ipv4_only: Vec::new(), killed: 0, killed_at: None, heard_first: 0 })
}

fn ended(was_ready: bool) -> Ended {
    Ended { code: Some(3), ran_ms: 40, was_ready, ready_ms: None, out_of_memory: false, process_limit: false }
}

fn on(id: u8, name: &str) -> On {
    On { id: [id; 16], name: name.into() }
}

/// A page on node one, with this open.
fn view(seen: Seen, open: Option<&str>) -> View {
    View {
        name: "page".into(),
        live: true,
        rev: "1.2".into(),
        job: false,
        memory: 1 << 30,
        sandbox: 64 << 20,
        ready_within: 10_000,
        ready_within_ms: 10_000,
        ports: vec![80, 81],
        held: None,
        open: open.map(|code| Open { code: code.into(), rev: "1.2".into(), removed: false, lacks: None }),
        full: 0,
        at: At::Placed(Placed { node: on(1, "one"), link: Link::Heard, phase: Phase::Placed, current: true, end: None, seen, mounts: false }),
        calls: Vec::new(),
        removed: None,
    }
}

fn at(f: impl FnOnce(&mut Placed), open: Option<&str>) -> View {
    let mut v = view(Seen::Nothing, open);
    if let At::Placed(p) = &mut v.at {
        f(p);
    }
    v
}

fn backoff(end: Ended) -> View {
    at(|p| (p.phase, p.end) = (Phase::Backoff, Some(end)), None)
}

fn nowhere(n: Nowhere, open: Option<&str>) -> View {
    View { at: At::Nowhere(n), ..view(Seen::Nothing, open) }
}

fn need() -> Nowhere {
    Nowhere { memory: 9, need: 11, volumes: 0, lacks: Vec::new(), pinned: None, fits: Vec::new(), nodes: vec![[7; 16]] }
}

fn asked(v: &View, running: i64) -> Answer {
    decide(v, running, &Times::shorter_by(1))
}

fn opens(v: &View, running: i64) -> (&'static str, BTreeMap<String, String>) {
    match asked(v, running) {
        Answer::Open { code, facts, .. } | Answer::Replace { code, facts, .. } => (code, facts),
        other @ (Answer::Nothing(_) | Answer::Wait(..) | Answer::End { .. } | Answer::Forget(_)) => panic!("{other:?}"),
    }
}

fn ends(v: &View, running: i64) -> &'static str {
    match asked(v, running) {
        Answer::End { reason, .. } => reason,
        other @ (Answer::Nothing(_) | Answer::Wait(..) | Answer::Open { .. } | Answer::Replace { .. } | Answer::Forget(_)) => panic!("{other:?}"),
    }
}

fn waits(v: &View, running: i64) -> Vec<Until> {
    match asked(v, running) {
        Answer::Wait(until, _) => until,
        other @ (Answer::Nothing(_) | Answer::Open { .. } | Answer::Replace { .. } | Answer::End { .. } | Answer::Forget(_)) => panic!("{other:?}"),
    }
}

fn quiet(v: &View, running: i64) {
    assert!(matches!(asked(v, running), Answer::Nothing(_)), "{:?}", asked(v, running));
}

fn facts(of: &[(&str, &str)]) -> BTreeMap<String, String> {
    [("workload", "page")].iter().chain(of).map(|(k, v)| ((*k).into(), (*v).into())).collect()
}

#[test]
fn each_end_has_its_code() {
    assert_eq!(opens(&backoff(ended(false)), 0), ("R0102", facts(&[("code", "3"), ("ran", "40")])));
    assert_eq!(opens(&backoff(ended(true)), 0), ("R0104", facts(&[("code", "3"), ("ran", "40")])));
    assert_eq!(opens(&backoff(Ended { ready_ms: Some(7), ..ended(true) }), 0).1["ready_for"], "7");
    assert_eq!(opens(&backoff(Ended { out_of_memory: true, process_limit: true, ..ended(true) }), 0), ("R0106", facts(&[("memory", "1073741824"), ("sandbox", "67108864"), ("ran", "40")])));
    assert_eq!(opens(&backoff(Ended { process_limit: true, ..ended(true) }), 0), ("R0121", facts(&[("code", "3"), ("ran", "40")])));
    assert_eq!(opens(&View { job: true, ..backoff(ended(true)) }, 0).0, "R0103");
    quiet(&backoff(Ended { code: None, ..ended(false) }), 0);
    quiet(&at(|p| p.phase = Phase::Done, None), 0);
    let failed = Seen::Failed { code: "R0101", facts: vec![("reason", "not-found".into())] };
    assert_eq!(opens(&view(failed, None), 0), ("R0101", facts(&[("reason", "not-found")])));
}

#[test]
fn what_runs_and_is_not_ready_is_said_once_it_should_be() {
    assert_eq!(waits(&view(running(None), None), 9_999), [Until::Time(10_000)]);
    assert_eq!(opens(&view(running(None), None), 10_000), ("R0105", facts(&[("ran", "10000"), ("ready_within", "10000"), ("ports", r#"["80"]"#)])));
    let with = |f: fn(&mut Running), open| {
        let Seen::Running(mut r) = running(None) else { unreachable!() };
        f(&mut r);
        view(Seen::Running(r), open)
    };
    assert_eq!(opens(&with(|r| r.silent.clear(), None), MIN).1["ports"], r#"["80","81"]"#);
    assert_eq!(opens(&with(|r| r.ipv4_only = vec![81], None), MIN), ("R0110", facts(&[("ran", "60000"), ("ready_within", "10000"), ("port", "81")])));
    let killed = with(|r| (r.killed, r.killed_at, r.ready) = (2, Some(MIN), Some(0)), None);
    assert_eq!(opens(&killed, 2 * MIN), ("R0108", facts(&[("memory", "1073741824"), ("sandbox", "67108864"), ("kills", "2"), ("since", "60000")])));
    let still = with(|r| (r.killed, r.killed_at, r.ready) = (2, Some(MIN), Some(0)), Some("R0108"));
    assert_eq!(waits(&still, 2 * MIN), [Until::Time(11 * MIN)]);
    assert_eq!(ends(&still, 11 * MIN), "ready");
    // Counted before the control plane started: that opens nothing, and ends nothing at once.
    quiet(&with(|r| (r.killed, r.ready) = (2, Some(0)), None), 0);
    assert_eq!(waits(&with(|r| (r.killed, r.ready) = (2, Some(0)), Some("R0108")), 0), [Until::Time(10 * MIN)]);
}

#[test]
fn a_callee_that_is_not_ready_is_named_and_two_that_call_each_other_hide_nothing() {
    let callee = |ready, code: Option<&str>, calls_back| Callee { name: "db".into(), id: "7".into(), ready, code: code.map(Into::into), calls_back };
    let opens = |c| opens(&View { calls: vec![c], ..view(running(None), None) }, MIN);
    assert_eq!(opens(callee(Some(false), Some("R0102"), false)), ("R0107", facts(&[("ran", "60000"), ("callee", "db"), ("callee_id", "7"), ("callee_code", "R0102")])));
    assert_eq!(opens(callee(None, Some("R0117"), false)).0, "R0107");
    assert!(!opens(callee(Some(false), None, false)).1.contains_key("callee_code"));
    // Not known to be anything, and ready with a child killed for memory.
    assert_eq!(opens(callee(None, None, false)).0, "R0105");
    assert_eq!(opens(callee(Some(true), Some("R0108"), false)).0, "R0105");
    for soft in [None, Some("R0105"), Some("R0107")] {
        assert_eq!(opens(callee(Some(false), soft, true)).0, "R0105");
    }
    assert_eq!(opens(callee(Some(false), Some("R0102"), true)).0, "R0107");
}

/// Nothing is said of a node that was not heard yet, until it had the time to be.
#[test]
fn a_silent_node_is_said_after_its_grace() {
    let silent = |open| at(|p| p.link = Link::Quiet { since: 5, wall: 99 }, open);
    assert_eq!(waits(&silent(None), 6), [Until::Time(30_005), Until::Node([1; 16])]);
    assert_eq!(waits(&silent(Some("R0102")), 6), [Until::Time(30_005), Until::Node([1; 16])]);
    assert_eq!(opens(&silent(None), 30_005), ("R0117", facts(&[("node", "one"), ("since", "99"), ("then", "stays")])));
    assert_eq!(ends(&view(Seen::Nothing, Some("R0117")), 0), "lifted");
    assert_eq!(opens(&view(running(None), Some("R0117")), MIN).0, "R0105");
    // What ran before says nothing of a revision that is to come.
    quiet(&at(|p| (p.current, p.phase, p.end) = (false, Phase::Backoff, Some(ended(false))), None), 0);
}

#[test]
fn a_workload_on_no_node_says_what_it_needs() {
    let v = nowhere(Nowhere { volumes: 5, lacks: vec!["volumes".into()], ..need() }, None);
    assert_eq!(opens(&v, 0), ("R0120", facts(&[("need", "11"), ("memory", "9"), ("volumes", "5"), ("lacks", r#"["volumes"]"#)])));
    // One that is open says what the nodes deliver by now.
    let open = |lacks: &str| View { open: Some(Open { code: "R0120".into(), rev: "1.2".into(), removed: false, lacks: Some(lacks.into()) }), ..v.clone() };
    assert_eq!(waits(&open(r#"["volumes"]"#), 0), [Until::Room(Need { memory: 11, volumes: 5 }), Until::Node([7; 16])]);
    assert_eq!(opens(&open(r#"["files"]"#), 0).0, "R0120");
    let quiet_node = Link::Quiet { since: 0, wall: 0 };
    let soon = nowhere(Nowhere { fits: vec![(on(1, "one"), quiet_node)], ..need() }, None);
    assert_eq!(waits(&soon, 1), [Until::Time(30_000), Until::Node([1; 16])]);
    assert_eq!(opens(&soon, 30_000).0, "R0120");
    assert_eq!(waits(&nowhere(Nowhere { fits: vec![(on(1, "one"), Link::Heard)], ..need() }, None), 1), [Until::Time(10_001)]);
    let pinned = |link, open| nowhere(Nowhere { pinned: Some(("data".into(), on(1, "one"), link)), ..need() }, open);
    assert_eq!(opens(&pinned(quiet_node, None), 30_000), ("R0111", facts(&[("volume", "data"), ("node", "one")])));
    // One that is open from when the node was silent says once that it was removed.
    let mut gone = pinned(Link::Gone, None);
    for open in [None, Some(false)] {
        gone.open = open.map(|removed| Open { code: "R0111".into(), rev: "1.2".into(), removed, lacks: None });
        assert_eq!(opens(&gone, 0), ("R0111", facts(&[("volume", "data"), ("node", "one"), ("removed", "one")])));
    }
    gone.open = Some(Open { code: "R0111".into(), rev: "1.2".into(), removed: true, lacks: None });
    quiet(&gone, 0);
    assert_eq!(waits(&pinned(quiet_node, None), 0), [Until::Time(30_000), Until::Node([1; 16])]);
    assert_eq!(opens(&pinned(Link::Heard, None), 0).0, "R0120");
    for code in ["R0111", "R0120"] {
        assert_eq!(ends(&view(Seen::Nothing, Some(code)), 0), "lifted");
    }
}

#[test]
fn a_hold_stands_over_everything_else() {
    let held = |open| View { held: Some((7, "ann".into())), full: 10 * MIN, ..View { open, ..backoff(ended(false)) } };
    assert_eq!(opens(&held(None), 0), ("R0113", facts(&[("since", "7"), ("by", "ann")])));
    quiet(&held(Some(Open { code: "R0113".into(), rev: "1.1".into(), removed: false, lacks: None })), 0);
    let lifted = View { full: 10 * MIN, ..view(Seen::Nothing, Some("R0113")) };
    assert_eq!(ends(&lifted, 0), "lifted");
}

#[test]
fn a_call_that_was_removed_explains_a_failure() {
    let times = Times::shorter_by(1);
    let stands = Removed::Stands { other: "db".into(), changeset: "c".into(), by: "ann".into(), at: 4 };
    let v = View { removed: Some(stands.clone()), ..backoff(ended(true)) };
    assert!(asks_removed(&v, 0, &times));
    let want = facts(&[("other", "db"), ("changeset", "c"), ("by", "ann"), ("at", "4"), ("failing", "R0104")]);
    assert_eq!(opens(&v, 0), ("R0119", want));
    let of_memory = View { removed: Some(stands), ..backoff(Ended { out_of_memory: true, ..ended(true) }) };
    assert!(!asks_removed(&of_memory, 0, &times));
    assert_eq!(opens(&of_memory, 0).0, "R0106");
    let open = |seen, removed| View { removed, full: 10 * MIN, ..view(seen, Some("R0119")) };
    // The call is declared again: it stays until the workload is ready or fails without it.
    quiet(&open(Seen::Nothing, Some(Removed::Lifted)), 0);
    let fails = View { open: open(Seen::Nothing, None).open, ..backoff(ended(false)) };
    assert_eq!(opens(&View { removed: Some(Removed::Lifted), full: 10 * MIN, ..fails }, 0).0, "R0102");
    assert_eq!(waits(&open(running(Some(0)), None), 9_999), [Until::Time(10_000)]);
    assert_eq!(ends(&open(running(Some(0)), None), 10 * MIN), "ready");
}

#[test]
fn it_ends_when_ready_or_when_something_else_is_wrong() {
    assert_eq!(ends(&view(running(Some(0)), Some("R0102")), 0), "ready");
    assert_eq!(opens(&View { open: Some(Open { code: "R0102".into(), rev: "1.2".into(), removed: false, lacks: None }), ..view(running(None), None) }, MIN).0, "R0105");
    // Between two tries it is not known to be well.
    quiet(&view(Seen::Nothing, Some("R0102")), 0);
    quiet(&View { open: Some(Open { code: "R0102".into(), rev: "1.2".into(), removed: false, lacks: None }), ..backoff(ended(false)) }, 0);
    assert!(matches!(asked(&View { live: false, ..view(Seen::Nothing, Some("R0102")) }, 0), Answer::Forget(_)));
}

/// As it was seen once: a call is removed by a revision that needs no new generation, the one that
/// runs ends, and the next is of the new revision. That one ends too, and the row that says so is
/// held for half a minute by its controller's budget. The workload is down all that time.
#[test]
fn a_new_revision_that_is_placed_hides_no_failure() {
    let removed = Some(Removed::Stands { other: "db".into(), changeset: "c".into(), by: "ann".into(), at: 4 });
    let first = View { removed: removed.clone(), ..backoff(ended(true)) };
    assert_eq!(opens(&first, 0).0, "R0119");
    let next = |v: View| View { rev: "1.3".into(), removed: removed.clone(), open: view(Seen::Nothing, Some("R0119")).open, ..v };
    // It is placed, and then it has ended and its row does not say so: the same to whoever decides.
    quiet(&next(view(Seen::Nothing, None)), 30_000);
    assert_eq!(waits(&next(view(running(None), None)), 0), [Until::Time(10_000)]);
    // What is said next is of the new revision, whether it fails or is well.
    assert_eq!(opens(&next(backoff(ended(false))), 0).1["failing"], "R0102");
    assert_eq!(ends(&next(view(running(Some(0)), None)), MIN), "ready");
}

/// Six in hand, and one more for each hundred seconds, whatever the workload does.
#[test]
fn what_comes_and_goes_is_written_no_more_than_its_bucket_lets_it() {
    let (mut full, mut open, mut written, mut now) = (0, None, Vec::new(), 0);
    while now < 20 * MIN {
        let well = now % 2_000 == 0;
        let v = View { full, open: open.map(|code: &str| Open { code: code.into(), rev: "1.2".into(), removed: false, lacks: None }), ..if well { view(running(Some(0)), None) } else { backoff(ended(true)) } };
        match asked(&v, now) {
            Answer::Open { code, full: f, .. } => (open, full) = (Some(code), f),
            Answer::End { full: f, .. } => (open, full) = (None, f),
            Answer::Nothing(_) | Answer::Wait(..) => (),
            other @ (Answer::Replace { .. } | Answer::Forget(_)) => panic!("{other:?}"),
        }
        if full > 0 && written.last() != Some(&full) {
            written.push(full);
        }
        now += 1_000;
    }
    // Six, and twelve for twenty minutes.
    assert!((15..=18).contains(&written.len()), "{}", written.len());
}
