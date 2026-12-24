//! A key that a controller makes and keeps for itself (ADR 0029), and the certificates that have
//! such keys (ADR 0025): that of the cluster's own domain, and those that an authority outside
//! issues. All of it is made with nobody asked, also when a value is lost.
//!
//! An authority outside counts every order against a limit, and takes no name for one that would make
//! a second request the same as the first. So the row says that an order is asked for before it is,
//! and one that nothing is known of counts as one that failed: whatever ends in between, the next
//! waits its pause ([`may_begin`]).

/// A controller's own key, as the store has it and as its value was last looked for.
#[derive(Clone, Copy, Debug)]
pub struct Key {
    pub newest: Option<Version>,
    /// The secret that has its name is someone else's.
    pub taken: bool,
}

#[derive(Clone, Copy, Debug)]
pub struct Version {
    pub n: i64,
    /// When the version before it was made, on the wall clock.
    pub before: Option<i64>,
    /// The last look for its value: when, on the running clock, and whether it was there. None: there
    /// was none since the control plane started.
    pub look: Option<(i64, bool)>,
}

/// Both clocks, in milliseconds.
#[derive(Clone, Copy, Debug)]
pub struct Now {
    pub wall: i64,
    pub running: i64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum KeyNow {
    Make,
    /// Whoever wrote the secret of its name has to delete it.
    Taken,
    Look,
    /// Its value is lost, and the version before it was made less than a period ago: the next is made
    /// at this time on the wall clock. So one loss is mended at once, and a folder that keeps nothing
    /// has two versions made in a period, not versions without end.
    Rest { until: i64 },
    /// It is there. The next look is at this time on the running clock.
    There { n: i64, until: i64 },
}

/// What comes next for a key that is looked for once in a period.
pub fn key(key: &Key, period: i64, now: Now) -> KeyNow {
    if key.taken {
        return KeyNow::Taken;
    }
    let Some(v) = key.newest else { return KeyNow::Make };
    match v.look {
        Some((_, false)) => {
            let until = v.before.map(|at| at.saturating_add(period)).filter(|until| *until > now.wall);
            until.map_or(KeyNow::Make, |until| KeyNow::Rest { until })
        }
        Some((at, true)) if at.saturating_add(period) > now.running => KeyNow::There { n: v.n, until: at.saturating_add(period) },
        Some((_, true)) | None => KeyNow::Look,
    }
}

/// A domain whose certificate the cluster's own authority issues.
#[derive(Clone, Copy, Debug)]
pub struct Domain {
    /// It is there, and has its certificates from the cluster.
    pub wants: bool,
    /// A look at its newest version issues a certificate for it too.
    pub key: Key,
    pub row: Option<Row>,
}

/// The certificate as its row has it.
#[derive(Clone, Copy, Debug)]
pub struct Row {
    /// The version of the key that the chain in it is for, and when its successor is due, on the wall
    /// clock. None: no chain is in it, or one for another name.
    pub serves: Option<(i64, i64)>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Next {
    /// It has none, and is to have none.
    Nothing,
    /// The row goes with what it was for.
    End,
    /// A new version of the key, and in the same entry the row that names it, if there is none. Of the
    /// versions before, this one is still served.
    MakeKey { row: bool, serves: Option<i64> },
    Taken,
    /// Has the authority issue a certificate for the newest version of the key.
    Issue,
    /// Puts what the authority issued in the row. The gateways are sent it from there.
    Serve,
    /// Until a time on the wall clock or one on the running clock, whichever comes first.
    Wait { wall: i64, running: Option<i64> },
}

pub fn next(d: &Domain, period: i64, now: Now) -> Next {
    if !d.wants {
        return if d.row.is_some() { Next::End } else { Next::Nothing };
    }
    let serves = d.row.and_then(|r| r.serves);
    let newest = d.key.newest.map(|v| v.n);
    let make = |serves: Option<i64>| Next::MakeKey { row: d.row.is_none(), serves };
    match key(&d.key, period, now) {
        KeyNow::Taken => Next::Taken,
        // What is served needs its key as long as a gateway may be sent it, unless that is the lost one.
        KeyNow::Make => make(serves.map(|(n, _)| n).filter(|n| Some(*n) != newest)),
        KeyNow::Rest { until } => Next::Wait { wall: until, running: None },
        // A row names its key from the entry that makes both.
        KeyNow::Look | KeyNow::There { .. } if d.row.is_none() => make(None),
        KeyNow::Look => Next::Issue,
        KeyNow::There { n, until } => match serves {
            Some((served, due)) if served == n => {
                if due <= now.wall { make(Some(n)) } else { Next::Wait { wall: due, running: Some(until) } }
            }
            Some(_) | None => Next::Serve,
        },
    }
}

/// A domain whose certificate an authority outside issues (RFC 8555).
#[derive(Clone, Copy, Debug)]
pub struct Outside<'a> {
    /// It is to have its certificates from there. If not, there is an order left to end.
    pub wants: bool,
    pub key: Key,
    /// The key of the account at the authority. None: there is none. True: its name is someone else's.
    pub account: Option<bool>,
    /// The set-up of its DNS, as far as it was tried.
    pub tried: Tried,
    pub row: Option<Row>,
    pub order: Order,
    /// When orders were asked for in the last day, the newest first, on the running clock.
    pub begun: &'a [i64],
    pub advice: Advice,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Tried {
    /// Not as it is now, or it did not work.
    No,
    /// It works, and the row does not say so yet.
    Works,
    /// The row says so.
    Known,
}

/// The order that the row names, and what came of the last step with it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Order {
    None,
    /// One is asked for now.
    Asked,
    /// It was made, and has a name.
    Made,
    /// It was refused, or whoever asked is gone and nobody knows.
    Failed,
    /// The row has its name, and it goes on.
    Open,
    /// It needs values in the zone that the row does not name yet.
    Needs,
    /// It came to a certificate for the newest key.
    Issued,
    /// It came to nothing, and may have left something in the zone.
    Over,
    /// Nothing of it is in the zone.
    Away,
}

/// What the authority says of when to renew.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Advice {
    Ask,
    /// Other than the row has it.
    New,
    /// It is asked again at this time on the running clock.
    Until(i64),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Go {
    MakeKey { row: bool, serves: Option<i64> },
    MakeAccount,
    /// The secret of one of its keys is someone else's.
    Taken,
    /// Looks for the value of its newest key.
    Look,
    /// Tries the set-up of its DNS.
    Try,
    /// Writes that it works.
    Works,
    /// Writes that an order is asked for.
    Begin,
    Ask,
    /// Writes the order's name.
    Name,
    GoOn,
    /// Writes which values the order puts in the zone, before it does.
    Values,
    /// Puts the certificate in the row. The gateways are sent it from there.
    Serve,
    /// Takes what the order put in the zone out of it.
    Clear,
    /// Writes that there is no order any more.
    Close,
    Advise,
    /// Writes when it is renewed by the advice.
    Advised,
    /// Until a time on the wall clock or one on the running clock, whichever comes first.
    Wait { wall: Option<i64>, running: Option<i64> },
    Nothing,
}

/// The first and the longest pause between two orders.
const PAUSE_FIRST: i64 = 60_000;
const PAUSE_LAST: i64 = 3_600_000;

/// When the next order may be asked for, after those of the last day: the pause after the last
/// doubles with each, whatever came of them. So neither a failure, nor a restart, nor a folder that
/// keeps no key makes orders without end. `shorter` is for the pauses alone.
pub fn may_begin(begun: &[i64], shorter: impl Fn(i64) -> i64) -> i64 {
    let Some(last) = begun.first() else { return i64::MIN };
    let doubled = PAUSE_FIRST.saturating_mul(1 << (begun.len() - 1).min(16));
    last.saturating_add(shorter(doubled.min(PAUSE_LAST)))
}

/// When a certificate is renewed that came at `issued` and ends at `ends`, and whether that is by the
/// authority's advice. `part`, of 65,536, is where in the window it is asked for: each certificate has
/// its own, so that not all come at once. It is never before a third of what was left at its issue:
/// one that comes half used, or advice to renew at once, makes no order after order.
pub fn renewal(issued: i64, ends: i64, window: Option<(i64, i64)>, part: u16) -> (i64, bool) {
    let left = ends.saturating_sub(issued).max(0);
    let advised = window.filter(|(from, to)| from <= to).map(|(from, to)| from.saturating_add(to.saturating_sub(from) / 65_536 * i64::from(part)));
    match advised.filter(|at| *at < ends) {
        Some(at) => (at.max(issued.saturating_add(left / 3)), true),
        None => (issued.saturating_add(left / 3 * 2), false),
    }
}

/// What comes next. `period` is that of the looks for the key.
pub fn outside(d: &Outside<'_>, period: i64, shorter: impl Fn(i64) -> i64, now: Now) -> Go {
    if !d.wants {
        return match d.order {
            Order::None => Go::Nothing,
            Order::Asked | Order::Made | Order::Failed | Order::Away => Go::Close,
            Order::Open | Order::Needs | Order::Issued | Order::Over => Go::Clear,
        };
    }
    let serves = d.row.and_then(|r| r.serves);
    let newest = d.key.newest.map(|v| v.n);
    let (n, until) = match key(&d.key, period, now) {
        KeyNow::Taken => return Go::Taken,
        KeyNow::Make => return Go::MakeKey { row: d.row.is_none(), serves: serves.map(|(n, _)| n).filter(|n| Some(*n) != newest) },
        KeyNow::Rest { until } => return Go::Wait { wall: Some(until), running: None },
        KeyNow::Look | KeyNow::There { .. } if d.row.is_none() => return Go::MakeKey { row: true, serves: None },
        KeyNow::Look => return Go::Look,
        KeyNow::There { n, until } => (n, until),
    };
    let serves = serves.filter(|(served, _)| *served == n);
    match d.order {
        // It gave the certificate that is in the row, and is not ended yet.
        Order::Open | Order::Needs | Order::Issued if serves.is_some() => return Go::Clear,
        Order::Asked => return Go::Ask,
        Order::Made => return Go::Name,
        Order::Failed | Order::Away => return Go::Close,
        Order::Open => return Go::GoOn,
        Order::Needs => return Go::Values,
        Order::Issued => return Go::Serve,
        Order::Over => return Go::Clear,
        Order::None => {}
    }
    match d.tried {
        Tried::No => return Go::Try,
        Tried::Works => return Go::Works,
        Tried::Known => {}
    }
    match (serves, d.advice, d.account) {
        (Some((_, due)), _, _) if due <= now.wall => Go::MakeKey { row: false, serves: Some(n) },
        (Some(_), Advice::Ask, _) => Go::Advise,
        (Some(_), Advice::New, _) => Go::Advised,
        (Some((_, due)), Advice::Until(at), _) => Go::Wait { wall: Some(due), running: Some(at.min(until)) },
        (None, _, None) => Go::MakeAccount,
        (None, _, Some(true)) => Go::Taken,
        (None, _, Some(false)) => match may_begin(d.begun, shorter) {
            at if at > now.running => Go::Wait { wall: None, running: Some(at.min(until)) },
            _ => Go::Begin,
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloc::vec::Vec;

    const MIN: i64 = 60_000;
    const DAY: i64 = 24 * 60 * MIN;

    /// An authority that refuses every order, or a control plane that is killed as each is asked for:
    /// a day of it makes no more than the pauses let through, and never two that are open.
    #[test]
    fn neither_failures_nor_restarts_make_order_after_order() {
        for killed in [false, true] {
            let (mut now, mut order, mut begun, mut asked) = (0, Order::None, Vec::new(), 0);
            while now < DAY {
                let key = Key { newest: Some(Version { n: 2, before: None, look: Some((now, true)) }), taken: false };
                let lately: Vec<i64> = begun.iter().rev().copied().collect();
                let d = Outside { wants: true, key, account: Some(false), tried: Tried::Known, row: Some(Row { serves: Some((1, 0)) }), order, begun: &lately, advice: Advice::Ask };
                match outside(&d, 10 * MIN, |ms| ms, Now { wall: now, running: now }) {
                    Go::Begin => {
                        assert_eq!(order, Order::None);
                        begun.push(now);
                        order = Order::Asked;
                    }
                    Go::Ask => {
                        asked += 1;
                        // What is left after a kill is a row that says it was asked for.
                        order = if killed { Order::Failed } else { [Order::Failed, Order::Made][asked % 2] };
                    }
                    Go::Name => order = Order::Over,
                    Go::Clear => order = Order::Away,
                    Go::Close => order = Order::None,
                    Go::Wait { running: Some(at), .. } => {
                        assert!(at > now);
                        now = at;
                    }
                    other @ (Go::Wait { .. } | Go::MakeKey { .. } | Go::MakeAccount | Go::Taken | Go::Look | Go::Try | Go::Works | Go::GoOn | Go::Values | Go::Serve | Go::Advise | Go::Advised | Go::Nothing) => panic!("{other:?}"),
                }
            }
            assert!((24..32).contains(&asked), "{asked} orders in a day");
        }
    }

    #[test]
    fn a_renewal_is_as_advised_and_not_before_a_third() {
        assert_eq!(renewal(0, 90 * DAY, Some((60 * DAY, 62 * DAY)), 0), (60 * DAY, true));
        let (at, advised) = renewal(0, 90 * DAY, Some((60 * DAY, 62 * DAY)), u16::MAX);
        assert!(advised && (61 * DAY..=62 * DAY).contains(&at));
        assert_eq!(renewal(0, 90 * DAY, None, 7), (60 * DAY, false));
        // Renew at once, as after a revocation; a certificate that comes nearly used; no window at all.
        assert_eq!(renewal(0, 90 * DAY, Some((-DAY, -DAY)), 7), (30 * DAY, true));
        assert_eq!(renewal(80 * DAY, 90 * DAY, Some((60 * DAY, 62 * DAY)), 7).0, 80 * DAY + 10 * DAY / 3);
        assert_eq!(renewal(0, 90 * DAY, Some((95 * DAY, 99 * DAY)), 7), (60 * DAY, false));
    }
}
