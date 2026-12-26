//! Which volumes are of one run, when it is due, and what its end comes to.

use ng_decide::backups::*;
use ng_decide::times::Times;

const MIN: i64 = 60_000;
const HOUR: i64 = 60 * MIN;

fn w(calls: &[usize], mounts: &[usize]) -> Workload {
    Workload { calls: calls.to_vec(), mounts: mounts.to_vec() }
}

fn volumes(of: usize, all: &[Workload]) -> Vec<usize> {
    together(of, all).volumes.into_iter().collect()
}

const HERE: Candidate = Candidate { on: true, data: Data::Here, mounted: true, held: false, last_ms: 0 };

#[test]
fn a_set_is_closed_over_calls_both_ways_and_over_mounts() {
    // web calls api, which calls db; a job calls db too. Files are web's and the job's. cache is alone.
    let all = [w(&[1], &[0]), w(&[2], &[]), w(&[], &[1]), w(&[2], &[0, 2]), w(&[], &[3])];
    for of in [0, 1, 2] {
        assert_eq!(volumes(of, &all), [0, 1, 2]);
    }
    assert_eq!(volumes(3, &all), [3]);
    assert_eq!(together(1, &all).workloads.into_iter().collect::<Vec<_>>(), [0, 1, 2, 3]);
    // Workloads that call in a ring, and a volume that nothing mounts.
    assert_eq!(volumes(0, &[w(&[1], &[0]), w(&[0], &[1])]), [0, 1]);
    assert_eq!(volumes(9, &all), [9]);
}

#[test]
fn of_too_many_go_the_one_that_orders_and_those_that_waited_longest() {
    let all: Vec<Candidate> = (0..40).map(|n| Candidate { last_ms: 1_000 - n, ..HERE }).collect();
    let (go, out) = members(0, &all);
    assert_eq!(go, [0].into_iter().chain(9..40).collect::<Vec<_>>());
    assert_eq!(out, (1..9).map(|n| (n, LeftOut::TooMany)).collect::<Vec<_>>());
    // Those left out have waited longest by the next run.
    let next: Vec<Candidate> = all.iter().enumerate().map(|(n, c)| if go.contains(&n) { Candidate { last_ms: 2_000, ..*c } } else { *c }).collect();
    let (go, _) = members(1, &next);
    assert!((1..9).all(|n| go.contains(&n)));
}

#[test]
fn a_volume_that_no_run_may_take_is_left_out_with_its_word() {
    let set = [
        HERE,
        Candidate { on: false, data: Data::Lost, ..HERE },
        Candidate { data: Data::Lost, held: true, ..HERE },
        Candidate { data: Data::NotMade, ..HERE },
        Candidate { mounted: false, ..HERE },
        Candidate { held: true, ..HERE },
        Candidate { data: Data::Elsewhere, ..HERE },
    ];
    let (go, out) = members(0, &set);
    let words: Vec<&str> = out.iter().map(|(_, why)| why.word()).collect();
    assert_eq!((go, words), (vec![0], vec!["off", "lost", "not-made", "unmounted", "held", "other-node"]));
}

#[test]
fn a_run_is_due_after_a_period_and_sooner_after_a_failure() {
    let times = Times::shorter_by(1);
    let runs = Runs { period: HOUR, last_ms: 10 * HOUR, ended_ms: 10 * HOUR + 5, failures: 0, newest_ms: 10 * HOUR };
    assert_eq!(due(&runs, &times), 11 * HOUR);
    assert_eq!(due(&Runs { last_ms: 0, ..runs }, &times), 0);
    let after = |failures| due(&Runs { failures, ..runs }, &times) - runs.ended_ms;
    assert_eq!([1, 2, 3, 4, 5, 90].map(after), [5 * MIN, 10 * MIN, 20 * MIN, 40 * MIN, HOUR, HOUR]);
    assert_eq!(due(&Runs { failures: 1, period: MIN, ..runs }, &times) - runs.ended_ms, MIN);
    assert_eq!(late(&runs, &times), 12 * HOUR);
}

#[test]
fn a_run_ends_by_what_its_node_said_and_else_by_its_time() {
    let times = Times::shorter_by(1);
    let f = Flight::<()> { ordered_ms: HOUR, said: Said::Nothing, removed: false, withdrawn: false };
    let end = HOUR + 24 * HOUR;
    assert_eq!(comes(&f, end - 1, &times), Comes::Goes { until: end });
    assert_eq!(comes(&f, end, &times), Comes::Ends(Said::Failed(Why::Time)));
    assert_eq!(comes(&Flight { removed: true, ..f.clone() }, HOUR, &times), Comes::Ends(Said::Failed(Why::Cut)));
    assert_eq!(comes(&Flight { withdrawn: true, removed: true, ..f.clone() }, HOUR, &times), Comes::Withdrawn);
    // A backup that was made is one, though its volume is deleted by now and the time is over.
    let said = Said::Ended { after_ms: 5, members: vec![] };
    assert_eq!(comes(&Flight { withdrawn: true, said: said.clone(), ..f }, 2 * end, &times), Comes::Ends(said));
}

/// The record says which volumes a run was of. A node that leaves one out has no backup of it, and one
/// that names another is not believed.
#[test]
fn an_end_is_of_the_volumes_that_the_record_names() {
    let said = Said::Ended { after_ms: 1, members: vec![([9; 16], Ended::Good(9)), ([1; 16], Ended::Good(1))] };
    assert_eq!(each(&[[1; 16], [2; 16]], &said), (State::Partial, vec![Ended::Good(1), Ended::Failed(Why::Cut)]));
    assert_eq!(each(&[[1; 16]], &said), (State::Good, vec![Ended::Good(1)]));
    assert_eq!(each(&[[2; 16]], &said).0, State::Failed);
    assert_eq!(each::<()>(&[[1; 16]], &Said::Failed(Why::NotFrozen)), (State::Failed, vec![Ended::Failed(Why::NotFrozen)]));
}

#[test]
fn an_instant_is_never_later_than_now() {
    let said = |after_ms| Said::<()>::Ended { after_ms, members: vec![] };
    assert_eq!(instant(1_000, &said(50), 2_000), 1_050);
    for wrong in [1_001, i64::MAX, -1] {
        assert_eq!(instant(1_000, &said(wrong), 2_000), 1_000);
    }
    // The control plane's own clock was set back.
    assert_eq!(instant(1_000, &said(50), 10), 1_000);
}

#[test]
fn a_repository_is_read_back_whole_in_a_month_of_runs() {
    let big = 1 << 30;
    let round = |period: i64| {
        let (mut seen, mut last) = (std::collections::BTreeSet::new(), None);
        for _ in 0..30 * 24 * HOUR / period {
            let (n, of) = part(last, big, 0, period);
            seen.insert(n);
            last = Some((n, of));
        }
        (seen.len(), last.map(|(_, of)| of))
    };
    assert_eq!(round(24 * HOUR), (30, Some(30)));
    assert_eq!(round(6 * HOUR), (120, Some(120)));
    assert_eq!(round(HOUR), (256, Some(256)));
    assert_eq!(part(Some((4, 9)), 1_000, 0, HOUR), (1, 1));
    // It holds little, and changes much.
    assert_eq!(part(None, 1_000, 1 << 20, HOUR), (1, 256));
    // Half way of 30 is half way of 120.
    assert_eq!(part(Some((15, 30)), big, 0, 6 * HOUR), (61, 120));
    for nonsense in [(0, 0), (7, 3), (1, 0), (5, 1_000)] {
        assert_eq!(part(Some(nonsense), big, 0, HOUR), (1, 256));
    }
}

/// One instant is one run that has all of them, also where a newer one has some.
#[test]
fn a_restore_is_of_one_run_or_says_that_it_is_not() {
    let run = |instant, good: &[&'static str]| Past { instant, good: good.iter().copied().collect() };
    let runs = [run(10, &["data", "files"]), run(40, &["data"]), run(20, &["data", "files", "gone"]), run(30, &["files"])];
    let of = |volumes: &[&str], at| choose(volumes, &runs, at);
    assert_eq!((of(&["data", "files"], 100), of(&["data", "files"], 20), of(&["data", "files"], 19)), (Choice::One(2), Choice::One(2), Choice::One(0)));
    assert_eq!((of(&["data"], 100), of(&["files"], 39)), (Choice::One(1), Choice::One(3)));
    assert_eq!(of(&["data", "files", "new"], 100), Choice::Each(vec![Some(1), Some(3), None]));
    assert_eq!(of(&["data", "files"], 9), Choice::Each(vec![None, None]));
}
