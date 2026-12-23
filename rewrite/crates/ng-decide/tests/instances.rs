//! What "starts nothing twice" rests on, in the control plane: each row is one situation and the
//! one thing decided in it.

use ng_decide::instances::*;
use ng_decide::outcomes::Fact;

const GIB: i64 = 1 << 30;

fn facts(command: &str) -> Vec<(String, Fact)> {
    vec![("command".into(), Fact::Json(command.into())), ("image".into(), Fact::Str("page".into()))]
}

/// A node that is heard, and has nothing of the page.
fn node(name: &str, free: i64) -> Node {
    Node { name: name.into(), state: NodeState::Heard(None), runs_class: true, lacks: Vec::new(), free, held: 0 }
}

fn waits_for(name: &str) -> Until {
    Until::Node(name.into())
}

fn seen() -> Seen {
    Seen { current: true, here: true, ready_since: Some(0), end: None }
}

/// A page that runs: generation 3 on node one, which is heard.
fn runs() -> View {
    View {
        name: "page".into(),
        live: true,
        facts: facts("a"),
        memory: GIB,
        instance: Some(Instance {
            node: "one".into(),
            generation: 3,
            phase: Phase::Placed,
            failures: 0,
            due_ms: 0,
            placement: Some(facts("a")),
            job: false,
        }),
        // It is charged for the generation that runs.
        nodes: vec![Node { state: NodeState::Heard(Some(seen())), held: GIB + PER_INSTANCE, ..node("one", GIB) }],
    }
}

fn change(f: impl FnOnce(&mut View, &mut Instance, &mut Seen)) -> View {
    let mut v = runs();
    let (mut i, mut s) = (v.instance.take().expect("one"), seen());
    f(&mut v, &mut i, &mut s);
    v.instance = Some(i);
    v.nodes[0].state = NodeState::Heard(Some(s));
    v
}

fn act(v: &View, running: i64) -> Act {
    match decide(v, running) {
        Answer::Do(act, _) => act,
        other @ (Answer::Nothing(_) | Answer::Wait(..)) => panic!("{other:?}"),
    }
}

fn wait(v: &View, running: i64) -> (Vec<Until>, String) {
    match decide(v, running) {
        Answer::Wait(until, why) => (until, why),
        other @ (Answer::Nothing(_) | Answer::Do(..)) => panic!("{other:?}"),
    }
}

fn quiet(v: &View) {
    assert!(matches!(decide(v, 0), Answer::Nothing(_)), "{:?}", decide(v, 0));
}

#[test]
fn a_page_that_runs_is_left_alone() {
    quiet(&runs());
}

/// A placement made before a release has no copy of what that release added. Its instance goes on,
/// and starts again only for a value other than the one it has run with.
#[test]
fn a_copy_that_is_absent_is_the_default_its_field_came_with() {
    let added = |size: &str, scratch: &str| {
        let more = [("root_size".to_string(), Fact::Json(size.into())), ("scratch".to_string(), Fact::Json(scratch.into()))];
        facts("a").into_iter().chain(more).collect::<Vec<_>>()
    };
    quiet(&change(|v, _, _| v.facts = added("268435456", "[]")));
    for other in [added("536870912", "[]"), added("268435456", r#"["/tmp"]"#)] {
        assert!(matches!(act(&change(|v, _, _| v.facts = other), 0), Act::Next { reason: Reason::Revision, .. }));
    }
}

/// Whatever else is true, a node that is not heard is given nothing, and what waits for it says
/// whether it was heard before.
#[test]
fn nothing_is_decided_for_a_node_that_is_not_heard() {
    let states = [
        runs(),
        change(|v, _, _| v.facts = facts("b")),
        change(|v, _, _| v.live = false),
        change(|_, i, _| i.phase = Phase::Backoff),
        change(|v, i, _| (v.live, i.phase, i.placement) = (false, Phase::Stopped, None)),
    ];
    for mut v in states {
        v.nodes[0].state = NodeState::NotYet;
        let (until, not_yet) = wait(&v, 0);
        assert_eq!(until, [waits_for("one")]);
        v.nodes[0].state = NodeState::Silent;
        let (until, silent) = wait(&v, 0);
        assert_eq!(until, [waits_for("one")]);
        assert_ne!(not_yet, silent);
    }
    let mut first = runs();
    first.instance = None;
    for state in [NodeState::NotYet, NodeState::Silent] {
        first.nodes = vec![Node { state, ..node("one", 9 * GIB) }];
        assert_eq!(wait(&first, 0).0, [Until::Room(GIB + PER_INSTANCE), waits_for("one")]);
    }
    first.nodes = Vec::new();
    assert_eq!(wait(&first, 0).0, [Until::Room(GIB + PER_INSTANCE)]);
    quiet(&change(|v, i, _| (v.live, i.node) = (false, "removed".into())));
}

#[test]
fn a_first_placement_goes_where_there_is_room() {
    let mut v = runs();
    v.instance = None;
    let waits = [Until::Room(GIB + PER_INSTANCE), waits_for("one")];
    v.nodes = vec![node("one", GIB), node("three", 4 * GIB), node("two", 4 * GIB)];
    // The room of node one is the memory asked, without what each instance costs beside it.
    assert_eq!(act(&v, 0), Act::Place { node: "three".into() });
    v.nodes = vec![node("one", GIB)];
    assert_eq!(wait(&v, 0).0, waits);
    v.nodes = vec![node("one", GIB + PER_INSTANCE)];
    assert_eq!(act(&v, 0), Act::Place { node: "one".into() });
    v.nodes[0].runs_class = false;
    assert_eq!(wait(&v, 0).0, waits);
    v.nodes[0].runs_class = true;
    v.nodes[0].lacks = vec!["volumes".into()];
    assert_eq!(wait(&v, 0).0, waits);
}

#[test]
fn a_new_revision_is_the_next_generation() {
    let v = change(|v, i, _| (v.facts, i.failures) = (facts("b"), 4));
    assert_eq!(act(&v, 0), Act::Next { reason: Reason::Revision, failures: 0 });
    // The room it waits for is what is lacking beside the generation that ends.
    let full = change(|v, _, _| (v.facts, v.memory) = (facts("b"), 3 * GIB));
    assert_eq!(wait(&full, 0).0, [Until::Room(2 * GIB), waits_for("one")]);
    let lacks = change(|v, _, _| (v.facts, v.nodes[0].lacks) = (facts("b"), vec!["files".into()]));
    assert_eq!(wait(&lacks, 0).0, [waits_for("one")]);
}

#[test]
fn an_end_is_one_backoff_and_then_one_generation() {
    let ended = change(|_, i, s| (i.failures, s.end) = (1, Some(Exit::Code(0))));
    assert_eq!(act(&ended, 100), Act::Backoff { failures: 2, wait_ms: 10_000, due_ms: 10_100 });
    // The same end told again changes nothing: the row is in its backoff.
    let waits = change(|_, i, s| (i.phase, i.failures, i.due_ms, s.end) = (Phase::Backoff, 2, 10_100, Some(Exit::Code(0))));
    assert_eq!(wait(&waits, 10_099).0, [Until::Time(10_100)]);
    assert_eq!(act(&waits, 10_100), Act::Next { reason: Reason::Failure, failures: 2 });
    let many = change(|_, i, s| (i.failures, s.end) = (i64::MAX, Some(Exit::Signal(9))));
    assert_eq!(act(&many, 0), Act::Backoff { failures: i64::MAX, wait_ms: 300_000, due_ms: 300_000 });
}

/// Its node tells it until it is, and keeps its record as long.
#[test]
fn an_end_is_stored_whatever_else_is_asked_of_the_workload() {
    let stored = Act::Backoff { failures: 1, wait_ms: 5_000, due_ms: 5_000 };
    assert_eq!(act(&change(|v, _, s| (v.nodes[0].lacks, s.end) = (vec!["volumes".into()], Some(Exit::Code(3)))), 0), stored);
    assert_eq!(act(&change(|v, _, s| (v.live, s.end) = (false, Some(Exit::Code(3)))), 0), stored);
    assert_eq!(act(&change(|v, _, s| (v.facts, s.end) = (facts("b"), Some(Exit::Code(3)))), 0), stored);
    assert_eq!(act(&change(|v, _, s| (v.memory, v.facts, s.end) = (9 * GIB, facts("b"), Some(Exit::Code(3)))), 0), stored);
    // A new revision does not wait for the failure of the one before it.
    let new = change(|v, i, s| (v.facts, i.phase, i.failures, i.due_ms, s.end) = (facts("b"), Phase::Backoff, 1, 10_000, Some(Exit::Code(3))));
    assert_eq!(act(&new, 0), Act::Next { reason: Reason::Revision, failures: 0 });
}

/// As at a restart of the machine. One that is lost again and again waits as any failure does.
#[test]
fn the_first_loss_in_a_row_waits_for_nothing() {
    let lost = |before| change(|_, i, s| (i.failures, s.end) = (before, Some(Exit::Lost)));
    assert_eq!(act(&lost(0), 5), Act::Backoff { failures: 1, wait_ms: 0, due_ms: 5 });
    assert_eq!(act(&lost(1), 5), Act::Backoff { failures: 2, wait_ms: 10_000, due_ms: 10_005 });
    let next = change(|_, i, s| (i.phase, i.failures, i.due_ms, s.end) = (Phase::Backoff, 1, 5, Some(Exit::Lost)));
    assert_eq!(act(&next, 5), Act::Next { reason: Reason::Failure, failures: 1 });
}

#[test]
fn a_job_that_did_its_work_is_not_started_again() {
    let v = change(|_, i, s| (i.job, s.end) = (true, Some(Exit::Code(0))));
    assert_eq!(act(&v, 0), Act::Done);
    quiet(&change(|_, i, s| (i.job, i.phase, s.end) = (true, Phase::Done, Some(Exit::Code(0)))));
    let failed = change(|_, i, s| (i.job, s.end) = (true, Some(Exit::Code(1))));
    assert!(matches!(act(&failed, 0), Act::Backoff { failures: 1, .. }));
}

#[test]
fn failures_are_forgotten_after_a_long_time_ready() {
    let v = change(|_, i, s| (i.failures, s.ready_since) = (2, Some(1_000)));
    assert_eq!(wait(&v, 600_999).0, [Until::Time(601_000)]);
    assert_eq!(act(&v, 601_000), Act::Reset);
    quiet(&change(|_, i, s| (i.failures, s.ready_since) = (2, None)));
}

#[test]
fn a_deleted_workload_goes_when_its_node_has_nothing_of_it() {
    assert_eq!(act(&change(|v, _, _| v.live = false), 0), Act::Withdraw);
    let gone = |current, here| change(|v, i, s| (v.live, i.phase, i.placement, s.current, s.here) = (false, Phase::Stopped, None, current, here));
    assert_eq!(wait(&gone(true, true), 0).0, [waits_for("one")]);
    // The node does not have it yet, and a set that asks for it may be on its way there.
    assert_eq!(wait(&gone(false, false), 0).0, [Until::Applied, waits_for("one")]);
    assert_eq!(act(&gone(true, false), 0), Act::Remove);
}

#[test]
fn an_end_is_settled_when_the_store_holds_it_or_never_will() {
    let row = |on_this_node, generation, last_end| Some(EndHolder { on_this_node, placed: true, generation, last_end });
    assert!(!end_is_settled(row(true, 3, None), 3, "x"));
    assert!(!end_is_settled(row(true, 3, Some("older")), 3, "x"));
    assert!(end_is_settled(row(true, 3, Some("x")), 3, "x"));
    assert!(end_is_settled(row(true, 4, None), 3, "x"));
    assert!(end_is_settled(row(false, 3, None), 3, "x"));
    assert!(end_is_settled(Some(EndHolder { on_this_node: true, placed: false, generation: 3, last_end: None }), 3, "x"));
    assert!(end_is_settled(None, 3, "x"));
}

#[test]
fn a_node_keeps_memory_for_its_system() {
    assert_eq!(free(3 * GIB, GIB, 10, GIB), 2 * GIB);
    // It says it keeps less than it must.
    assert_eq!(free(4 * GIB, 0, 10, 0), 4 * GIB - (512 << 20));
    assert_eq!(free(2 * GIB, GIB, 15, 0), 3 * GIB);
    assert_eq!(free(0, 0, 20, GIB), -GIB);
}
