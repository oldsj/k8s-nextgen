//! The certificate of the cluster's own domain, from its first key to its renewal, and what a lost
//! key costs.

use ng_decide::certificates::{Domain, Key, Next, Now, Row, Version, next};

const PERIOD: i64 = 1000;
const NOW: Now = Now { wall: 1_000_000, running: 50_000 };

/// Its number, when the one before it was made, and the last look for it.
type Newest = (i64, Option<i64>, Option<(i64, bool)>);

fn domain(newest: Option<Newest>, row: Option<Option<(i64, i64)>>) -> Domain {
    let newest = newest.map(|(n, before, look)| Version { n, before, look });
    Domain { wants: true, key: Key { newest, taken: false }, row: row.map(|serves| Row { serves }) }
}

fn at(d: &Domain) -> Next {
    next(d, PERIOD, NOW)
}

#[test]
fn from_a_key_to_a_certificate_and_to_the_next() {
    let seen = Some((NOW.running - 10, true));
    let due = NOW.wall + 5;
    assert_eq!(at(&domain(None, None)), Next::MakeKey { row: true, serves: None });
    assert_eq!(at(&domain(Some((1, None, None)), Some(None))), Next::Issue);
    assert_eq!(at(&domain(Some((1, None, seen)), Some(None))), Next::Serve);
    assert_eq!(at(&domain(Some((1, None, seen)), Some(Some((1, due))))), Next::Wait { wall: due, running: Some(NOW.running - 10 + PERIOD) });
    // It is due. What is served goes on until the next is in the row.
    assert_eq!(at(&domain(Some((1, None, seen)), Some(Some((1, NOW.wall))))), Next::MakeKey { row: false, serves: Some(1) });
    assert_eq!(at(&domain(Some((2, Some(0), None)), Some(Some((1, NOW.wall))))), Next::Issue);
    assert_eq!(at(&domain(Some((2, Some(0), seen)), Some(Some((1, NOW.wall))))), Next::Serve);
    // The control plane started again, and nobody has looked.
    assert_eq!(at(&domain(Some((1, None, None)), Some(Some((1, due))))), Next::Issue);
    // A domain of its name was there before, with a key of its own.
    assert_eq!(at(&domain(Some((7, Some(0), None)), None)), Next::MakeKey { row: true, serves: None });
}

#[test]
fn a_lost_key_is_made_again_at_once_and_not_without_end() {
    let lost = Some((NOW.running, false));
    let (long_ago, just_now) = (Some(NOW.wall - PERIOD), Some(NOW.wall - 1));
    let served = |n| Some(Some((n, NOW.wall + 5)));
    // However new it is itself.
    assert_eq!(at(&domain(Some((1, None, lost)), served(1))), Next::MakeKey { row: false, serves: None });
    // The one before it is served, and stays.
    assert_eq!(at(&domain(Some((2, long_ago, lost)), served(1))), Next::MakeKey { row: false, serves: Some(1) });
    assert_eq!(at(&domain(Some((2, just_now, lost)), served(1))), Next::Wait { wall: NOW.wall - 1 + PERIOD, running: None });
}

#[test]
fn what_is_not_wanted_ends_and_what_is_someone_elses_is_left() {
    let mut d = domain(Some((1, None, None)), Some(Some((1, 0))));
    d.wants = false;
    assert_eq!(at(&d), Next::End);
    d.row = None;
    assert_eq!(at(&d), Next::Nothing);
    d.wants = true;
    d.key.taken = true;
    assert_eq!(at(&d), Next::Taken);
}
