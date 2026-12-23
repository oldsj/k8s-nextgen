//! A key that a controller makes and keeps for itself (ADR 0029), and the certificate of the
//! cluster's own domain, which has such a key (ADR 0025). All of it is made with nobody asked, also
//! when a value is lost.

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
