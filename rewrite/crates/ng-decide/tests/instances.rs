//! What "starts nothing twice" rests on, in the control plane: each row is one situation and the
//! one thing decided in it.

use ng_decide::copies::Fact;
use ng_decide::instances::*;
use ng_decide::times::Times;

const GIB: i64 = 1 << 30;
/// What a node is charged for an instance that declares 1 GiB.
const CHARGE: i64 = GIB + (72 << 20);

fn facts(command: &str) -> Vec<(String, Fact)> {
    vec![("command".into(), Fact::Json(command.into())), ("image".into(), Fact::Json("page".into()))]
}

/// A node's identity. It is made of its name here, and one that was removed has another ([`old`]).
fn id(name: &str) -> [u8; 16] {
    let mut id = [0; 16];
    id.iter_mut().zip(name.bytes()).for_each(|(to, from)| *to = from);
    id
}

fn on(name: &str) -> On {
    On { id: id(name), name: name.into() }
}

/// A node of this name that was removed.
fn old(name: &str) -> On {
    On { id: id(&format!("old {name}")), name: name.into() }
}

/// A node that is heard, and has nothing of the page.
fn node(name: &str, free: i64) -> Node {
    Node { id: id(name), name: name.into(), state: NodeState::Heard(None), runs_class: true, lacks: Vec::new(), apart: false, free, charged: 0, volumes: 0 }
}

fn room(memory: i64) -> Until {
    Until::Room(Need { memory, volumes: 0 })
}

fn waits_for(name: &str) -> Until {
    Until::Node(id(name))
}

fn seen() -> Seen {
    Seen { current: true, here: true, older: false, ready_since: Some(0), end: None, ran_ms: 0, ends: 0, runs: true }
}

/// A page that runs: generation 3 on node one, which is heard.
fn runs() -> View {
    View {
        name: "page".into(),
        live: true,
        held: false,
        facts: facts("a"),
        memory: GIB,
        volumes: Vec::new(),
        instance: Some(Instance {
            id: [0; 16],
            node: on("one"),
            generation: 3,
            phase: Phase::Placed,
            failures: 0,
            due_ms: 0,
            placement: Some(facts("a")),
            memory: GIB,
            job: false,
        }),
        // It is charged for the generation that runs.
        nodes: vec![Node { state: NodeState::Heard(Some(seen())), charged: CHARGE, ..node("one", GIB) }],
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

/// It ended this way, and its node runs it no longer.
fn ends(s: &mut Seen, how: Exit) {
    (s.end, s.ends, s.runs, s.ready_since) = (Some(how), 1, false, None);
}

fn asked(v: &View, running: i64) -> Answer {
    decide(v, running, &Times::shorter_by(1))
}

fn act(v: &View, running: i64) -> Act {
    match asked(v, running) {
        Answer::Do(act, _) => act,
        other @ (Answer::Nothing(_) | Answer::Wait(..)) => panic!("{other:?}"),
    }
}

fn wait(v: &View, running: i64) -> (Vec<Until>, String) {
    match asked(v, running) {
        Answer::Wait(until, why) => (until, why),
        other @ (Answer::Nothing(_) | Answer::Do(..)) => panic!("{other:?}"),
    }
}

fn quiet(v: &View) {
    assert!(matches!(asked(v, 0), Answer::Nothing(_)), "{:?}", asked(v, 0));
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
        assert_eq!(wait(&first, 0).0, [room(CHARGE), waits_for("one")]);
    }
    first.nodes = Vec::new();
    assert_eq!(wait(&first, 0).0, [room(CHARGE)]);
}

/// The next node of its name has nothing of it, and what the machine of the first says is not asked.
#[test]
fn what_was_on_a_removed_node_goes_to_another() {
    let gone = |f: &dyn Fn(&mut View, &mut Instance)| {
        change(|v, i, _| {
            (i.node, i.failures) = (old("one"), 2);
            // The next node of that name is heard, and is charged for nothing of the page.
            v.nodes = vec![node("one", 0)];
            f(v, i);
        })
    };
    let full = gone(&|_, _| ());
    assert_eq!(act(&full, 0), Act::Leave);
    let waiting = gone(&|_, i| (i.phase, i.placement) = (Phase::Waiting, None));
    assert_eq!(wait(&waiting, 0).0, [room(CHARGE), waits_for("one")]);
    let again = |reason| Act::Again { node: id("two"), reason };
    let with_two = |mut v: View| {
        v.nodes.push(node("two", 4 * GIB));
        v
    };
    for (phase, reason) in [(Phase::Placed, Reason::Lost), (Phase::Backoff, Reason::Lost), (Phase::Stopped, Reason::Lost), (Phase::Waiting, Reason::Lost), (Phase::Held, Reason::Lifted)] {
        assert_eq!(act(&with_two(gone(&|_, i| i.phase = phase)), 0), again(reason), "{phase:?}");
    }
    // A job that did its work there did it, until it is another job.
    let job = |command: &str| with_two(gone(&|v, i| (v.facts, i.job, i.phase) = (facts(command), true, Phase::Done)));
    quiet(&job("a"));
    assert_eq!(act(&job("b"), 0), again(Reason::Revision));
    // Nothing is waited for that only the removed node could say.
    assert_eq!(act(&gone(&|v, _| v.held = true), 0), Act::Hold);
    quiet(&gone(&|v, i| (v.held, i.phase) = (true, Phase::Held)));
    for phase in [Phase::Placed, Phase::Stopped, Phase::Waiting, Phase::Held] {
        assert_eq!(act(&gone(&|v, i| (v.live, i.phase) = (false, phase)), 0), Act::Remove);
    }
    // Its volume is on that machine, and it goes nowhere without it.
    let data = || vec![Volume { name: "data".into(), bytes: GIB, node: Some(old("one")), in_use: false }];
    assert_eq!(act(&with_two(gone(&|v, _| v.volumes = data())), 0), Act::Leave);
    quiet(&with_two(gone(&|v, i| (v.volumes, i.phase) = (data(), Phase::Waiting))));
}

#[test]
fn a_first_placement_goes_where_there_is_room() {
    let mut v = runs();
    v.instance = None;
    let waits = [room(CHARGE), waits_for("one")];
    v.nodes = vec![node("one", GIB), node("three", 4 * GIB), node("two", 4 * GIB)];
    // The room of node one is the memory asked, without what each instance costs beside it.
    assert_eq!(act(&v, 0), Act::Place { node: id("three") });
    v.nodes = vec![node("one", GIB)];
    assert_eq!(wait(&v, 0).0, waits);
    v.nodes = vec![node("one", CHARGE)];
    assert_eq!(act(&v, 0), Act::Place { node: id("one") });
    v.nodes[0].runs_class = false;
    assert_eq!(wait(&v, 0).0, waits);
    v.nodes[0].runs_class = true;
    v.nodes[0].lacks = vec!["volumes".into()];
    assert_eq!(wait(&v, 0).0, waits);
    // The one that has the work, and one with more room.
    v.nodes = vec![node("one", CHARGE), Node { apart: true, ..node("two", 9 * GIB) }];
    assert_eq!(act(&v, 0), Act::Place { node: id("one") });
    assert!(v.is_apart());
    v.nodes[0].free = 0;
    assert_eq!(wait(&v, 0).0, [room(CHARGE), waits_for("one"), waits_for("two")]);
}

#[test]
fn a_new_revision_is_the_next_generation() {
    let v = change(|v, i, _| (v.facts, i.failures) = (facts("b"), 4));
    assert_eq!(act(&v, 0), Act::Next { reason: Reason::Revision, failures: 0, charge: CHARGE });
    // The room it waits for is what is lacking beside the generation that ends.
    let full = change(|v, _, _| (v.facts, v.memory) = (facts("b"), 3 * GIB));
    assert_eq!(wait(&full, 0).0, [room(2 * GIB), waits_for("one")]);
    let lacks = change(|v, _, _| (v.facts, v.nodes[0].lacks) = (facts("b"), vec!["files".into()]));
    assert_eq!(wait(&lacks, 0).0, [waits_for("one")]);
}

/// What ran before a generation runs on until that has started, which it may never do. Its node is
/// charged for it until the node says that nothing older is left.
#[test]
fn a_node_is_charged_for_what_may_still_run() {
    let least = |v: &View| Act::Next { reason: Reason::Revision, failures: 0, charge: v.nodes[0].charged };
    let smaller = change(|v, _, _| (v.facts, v.memory) = (facts("b"), 32 << 20));
    assert_eq!(act(&smaller, 0), least(&smaller));
    // Generation 3 is the smaller one now, and is charged what the one before it was.
    let after = |f: fn(&mut View, &mut Instance, &mut Seen)| {
        change(|v, i, s| {
            (v.memory, i.memory) = (32 << 20, 32 << 20);
            f(v, i, s);
        })
    };
    let settled = Act::Settle { charge: 104 << 20 };
    assert_eq!(act(&after(|_, _, _| ()), 0), settled);
    assert_eq!(act(&after(|_, i, s| (i.phase, i.failures, i.due_ms, s.runs) = (Phase::Backoff, 1, 9, false)), 0), settled);
    // Whatever keeps the next one waiting, this is given back.
    assert_eq!(act(&after(|v, _, _| (v.facts, v.memory) = (facts("b"), 9 * GIB)), 0), settled);
    quiet(&after(|_, _, s| s.older = true));
    let again = after(|v, _, s| (v.facts, s.older) = (facts("c"), true));
    assert_eq!(act(&again, 0), least(&again));
    // What it has by the set it had before says nothing.
    assert_eq!(wait(&after(|_, _, s| s.current = false), 0).0, [Until::Applied]);
    assert_eq!(wait(&after(|_, i, s| (i.phase, i.due_ms, s.current, s.runs) = (Phase::Backoff, 9, false, false)), 0).0, [Until::Time(9), Until::Applied]);
}

#[test]
fn an_end_is_one_backoff_and_then_one_generation() {
    let ended = change(|_, i, s| (i.failures, ()) = (1, ends(s, Exit::Code(0))));
    assert_eq!(act(&ended, 100), Act::Backoff { failures: 2, wait_ms: 10_000, due_ms: 10_100 });
    let waits = change(|_, i, s| (i.phase, i.failures, i.due_ms, s.runs) = (Phase::Backoff, 2, 10_100, false));
    assert_eq!(wait(&waits, 10_099).0, [Until::Time(10_100)]);
    assert_eq!(act(&waits, 10_100), Act::Next { reason: Reason::Failure, failures: 2, charge: CHARGE });
    let many = change(|_, i, s| (i.failures, ()) = (i64::MAX, ends(s, Exit::Signal(9))));
    assert_eq!(act(&many, 0), Act::Backoff { failures: i64::MAX, wait_ms: 300_000, due_ms: 300_000 });
}

/// Up to a quarter longer, by the instance alone, after the longest wait too. The agent's copy is
/// held to the same figures (`ng-agent`'s worker).
#[test]
fn a_wait_is_spread_by_the_instance() {
    let id = |a, b| [1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, a, b];
    let waits = |a, b, before| {
        let v = change(|_, i, s| (i.id, i.failures, ()) = (id(a, b), before, ends(s, Exit::Code(1))));
        let Act::Backoff { wait_ms, due_ms, .. } = act(&v, 100) else { panic!("no wait") };
        assert_eq!(due_ms, 100 + wait_ms);
        wait_ms
    };
    assert_eq!([waits(0, 0, 0), waits(0x80, 0, 0), waits(0x12, 0x34, 6), waits(0xff, 0xff, 6)], [5_000, 5_625, 305_333, 375_000]);
    let lost = change(|_, i, s| (i.id, ()) = (id(0xff, 0xff), ends(s, Exit::Lost)));
    assert_eq!(act(&lost, 5), Act::Backoff { failures: 1, wait_ms: 0, due_ms: 5 });
}

/// Its node tells it until it is, and keeps its record as long.
#[test]
fn an_end_is_stored_whatever_else_is_asked_of_the_workload() {
    let stored = Act::Backoff { failures: 1, wait_ms: 5_000, due_ms: 5_000 };
    assert_eq!(act(&change(|v, _, s| (v.nodes[0].lacks, ()) = (vec!["volumes".into()], ends(s, Exit::Code(3)))), 0), stored);
    assert_eq!(act(&change(|v, _, s| (v.live, ()) = (false, ends(s, Exit::Code(3)))), 0), stored);
    assert_eq!(act(&change(|v, _, s| (v.facts, ()) = (facts("b"), ends(s, Exit::Code(3)))), 0), stored);
    assert_eq!(act(&change(|v, _, s| (v.memory, v.facts, ()) = (9 * GIB, facts("b"), ends(s, Exit::Code(3)))), 0), stored);
    // A new revision does not wait for the failure of the one before it.
    let new = change(|v, i, s| (v.facts, i.phase, i.failures, i.due_ms, s.runs) = (facts("b"), Phase::Backoff, 1, 10_000, false));
    assert_eq!(act(&new, 0), Act::Next { reason: Reason::Revision, failures: 0, charge: CHARGE });
}

/// As at a restart of the machine. One that is lost again and again waits as any failure does.
#[test]
fn the_first_loss_in_a_row_waits_for_nothing() {
    let lost = |before| change(|_, i, s| (i.failures, ()) = (before, ends(s, Exit::Lost)));
    assert_eq!(act(&lost(0), 5), Act::Backoff { failures: 1, wait_ms: 0, due_ms: 5 });
    assert_eq!(act(&lost(1), 5), Act::Backoff { failures: 2, wait_ms: 10_000, due_ms: 10_005 });
    let next = change(|_, i, s| (i.phase, i.failures, i.due_ms, s.runs) = (Phase::Backoff, 1, 5, false));
    assert_eq!(act(&next, 5), Act::Next { reason: Reason::Failure, failures: 1, charge: CHARGE });
}

/// As at two planned restarts of the machine, one soon after the other. It neither counts nor makes
/// what failed before forgotten.
#[test]
fn a_loss_after_a_while_is_no_failure() {
    let lost = |before, ran| change(|_, i, s| (i.failures, s.ran_ms, ()) = (before, ran, ends(s, Exit::Lost)));
    assert_eq!(act(&lost(0, 10_000), 5), Act::Backoff { failures: 0, wait_ms: 0, due_ms: 5 });
    assert_eq!(act(&lost(3, 10_000), 5), Act::Backoff { failures: 3, wait_ms: 0, due_ms: 5 });
    assert_eq!(act(&lost(1, 9_999), 5), Act::Backoff { failures: 2, wait_ms: 10_000, due_ms: 10_005 });
    let own = change(|_, i, s| (i.failures, s.ran_ms, ()) = (0, 10_000, ends(s, Exit::Code(0))));
    assert_eq!(act(&own, 5), Act::Backoff { failures: 1, wait_ms: 5_000, due_ms: 5_005 });
    let job = change(|_, i, s| (i.job, s.ran_ms, ()) = (true, 10_000, ends(s, Exit::Lost)));
    assert_eq!(act(&job, 5), Act::Backoff { failures: 0, wait_ms: 0, due_ms: 5 });
}

#[test]
fn a_job_that_did_its_work_is_not_started_again() {
    let v = change(|_, i, s| (i.job, ()) = (true, ends(s, Exit::Code(0))));
    assert_eq!(act(&v, 0), Act::Done);
    quiet(&change(|_, i, s| (i.job, i.phase, s.runs) = (true, Phase::Done, false)));
    let failed = change(|_, i, s| (i.job, ()) = (true, ends(s, Exit::Code(1))));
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

/// A node that was cut off starts by itself what ends, as another execution of the generation. When
/// it is back, all of it is counted, and nothing starts beside what runs.
#[test]
fn what_its_node_runs_again_is_not_started_again() {
    let again = |f: fn(&mut View, &mut Instance, &mut Seen)| {
        change(|v, i, s| {
            (s.end, s.ends, i.failures) = (Some(Exit::Code(1)), 3, 1);
            f(v, i, s);
        })
    };
    assert_eq!(act(&again(|_, _, _| ()), 0), Act::Runs { failures: 4 });
    assert_eq!(act(&again(|_, _, s| s.runs = false), 0), Act::Backoff { failures: 4, wait_ms: 40_000, due_ms: 40_000 });
    // It was in a backoff when its node was cut off.
    assert_eq!(act(&again(|_, i, _| (i.phase, i.due_ms) = (Phase::Backoff, 9)), 0), Act::Runs { failures: 4 });
    assert_eq!(act(&change(|_, i, _| (i.phase, i.failures, i.due_ms) = (Phase::Backoff, 2, 9)), 9), Act::Runs { failures: 2 });
}

#[test]
fn a_hold_stops_it_and_its_lift_starts_it_again() {
    assert_eq!(act(&change(|v, _, _| v.held = true), 0), Act::Withdraw);
    assert_eq!(act(&change(|v, i, s| (v.held, i.phase, s.runs) = (true, Phase::Backoff, false)), 0), Act::Withdraw);
    let stopped = |held, phase, here| change(|v, i, s| (v.held, i.phase, i.placement, i.failures, s.here, s.runs) = (held, phase, None, 0, here, false));
    assert_eq!(wait(&stopped(true, Phase::Stopped, true), 0).0, [waits_for("one")]);
    assert_eq!(act(&stopped(true, Phase::Stopped, false), 0), Act::Hold);
    quiet(&stopped(true, Phase::Held, false));
    for phase in [Phase::Stopped, Phase::Held] {
        assert_eq!(act(&stopped(false, phase, false), 0), Act::Next { reason: Reason::Lifted, failures: 0, charge: CHARGE });
    }
    // It has no room while it is held, and none is kept for it.
    let mut full = stopped(false, Phase::Held, false);
    (full.nodes[0].free, full.nodes[0].charged) = (GIB, 0);
    assert_eq!(wait(&full, 0).0, [room(CHARGE), waits_for("one")]);
    quiet(&change(|v, i, _| (v.held, i.job, i.phase) = (true, true, Phase::Done)));
    let mut first = runs();
    (first.held, first.instance) = (true, None);
    quiet(&first);
    let gone = change(|v, i, s| (v.live, v.held, i.phase, i.placement, s.here) = (false, true, Phase::Held, None, false));
    assert_eq!(act(&gone, 0), Act::Remove);
}

#[test]
fn a_volume_keeps_what_mounts_it_on_its_node() {
    let volume = |name: &str, node: Option<&str>| Volume { name: name.into(), bytes: 2 * GIB, node: node.map(on), in_use: false };
    let mut v = runs();
    v.instance = None;
    v.nodes = vec![Node { volumes: GIB, ..node("one", 9 * GIB) }, Node { volumes: 2 * GIB, ..node("two", 4 * GIB) }];
    v.volumes = vec![volume("data", None)];
    // The node with the most memory has no room for the volume.
    assert_eq!(act(&v, 0), Act::Place { node: id("two") });
    v.volumes.push(volume("more", None));
    let need = Need { memory: CHARGE, volumes: 4 * GIB };
    assert_eq!(wait(&v, 0).0, [Until::Room(need), waits_for("one"), waits_for("two")]);
    // One that is there needs no more room, and nothing else runs it.
    v.volumes = vec![volume("data", Some("one"))];
    assert_eq!(act(&v, 0), Act::Place { node: id("one") });
    v.nodes[0].state = NodeState::Silent;
    assert_eq!(wait(&v, 0).0, [room(CHARGE), waits_for("one")]);
    // What ran for one that is deleted has it still.
    v.volumes[0].in_use = true;
    assert_eq!(wait(&v, 0).0, [waits_for("one")]);
    // Its data is on a machine that was removed. The next node of that name is no home for it.
    v.volumes = vec![Volume { node: Some(old("two")), ..volume("data", None) }];
    quiet(&v);
    v.volumes = vec![volume("data", Some("one")), volume("more", Some("two"))];
    quiet(&v);
    // One that runs, and is to mount a volume of another node, leaves its own.
    let to = |phase, here| change(|v, i, s| (v.volumes, i.phase, s.here) = (vec![volume("data", Some("two"))], phase, here));
    assert_eq!(act(&to(Phase::Placed, true), 0), Act::Withdraw);
    assert_eq!(act(&to(Phase::Stopped, false), 0), Act::Remove);
    assert_eq!(group_free(3, 5, 6), 2);
    assert_eq!(group_free(3, 5, 1), 5);
    assert_eq!(group_free(3, 5, 9), 0);
}

#[test]
fn an_end_is_settled_when_the_store_counts_it_or_never_will() {
    let row = |on_this_node, generation, counted| Some(EndHolder { on_this_node, asked: true, generation, counted });
    assert!(!end_is_settled(row(true, 3, ""), 3, "x"));
    assert!(!end_is_settled(row(true, 3, "older"), 3, "x"));
    assert!(end_is_settled(row(true, 3, "w x y"), 3, "x"));
    assert!(end_is_settled(row(true, 4, ""), 3, "x"));
    assert!(end_is_settled(row(false, 3, ""), 3, "x"));
    assert!(end_is_settled(Some(EndHolder { on_this_node: true, asked: false, generation: 3, counted: "" }), 3, "x"));
    assert!(end_is_settled(None, 3, "x"));
}

#[test]
fn an_instance_is_given_what_it_declares_and_its_sandbox_beside_it() {
    assert_eq!(sizes(32 << 20), Sizes { limit: 96 << 20, charge: 104 << 20 });
    assert_eq!(sizes(GIB).charge, CHARGE);
}

#[test]
fn a_node_keeps_memory_for_its_system() {
    assert_eq!(free(3 * GIB, GIB, 10, GIB), 2 * GIB);
    // It says it keeps less than it must.
    assert_eq!(free(4 * GIB, 0, 10, 0), 4 * GIB - (512 << 20));
    assert_eq!(free(2 * GIB, GIB, 15, 0), 3 * GIB);
    assert_eq!(free(0, 0, 20, GIB), -GIB);
}
