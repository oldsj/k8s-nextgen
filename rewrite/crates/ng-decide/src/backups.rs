//! controller:backups, as pure functions: which volumes are backed up together, when a run is due, and
//! what its end comes to (ADR 0006).
//!
//! **What a run holds is worked out once, at its order.** After that its record says which volumes it
//! names, and nothing here is asked for the set again.

use crate::times::Times;
use alloc::collections::{BTreeMap, BTreeSet};
use alloc::vec::Vec;

/// The most volumes of one run, as the node protocol has it: more are not frozen and thawed within the
/// 10 s that a writer may wait.
pub const MOST: usize = 32;

/// The time in which all that the newest backup rests on is read back once.
const MONTH: i64 = 30 * 86_400_000;
/// The most parts that a repository is read back in: its packs are told apart by one byte.
const PARTS: i64 = 256;
/// A repository that stays under this is read back whole in each run.
const SMALL: i64 = 64 << 20;

/// What a workload calls and mounts, as places in a list of workloads and in one of volumes.
#[derive(Clone, Debug, Default)]
pub struct Workload {
    pub calls: Vec<usize>,
    pub mounts: Vec<usize>,
}

/// What belongs together with a volume: the workloads that mount it, those that they call or that call
/// them, and so on, and every volume that one of them mounts.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Together {
    pub workloads: BTreeSet<usize>,
    pub volumes: BTreeSet<usize>,
}

pub fn together(volume: usize, workloads: &[Workload]) -> Together {
    let (mut callers, mut mounted) = (BTreeMap::<usize, Vec<usize>>::new(), BTreeMap::<usize, Vec<usize>>::new());
    for (n, w) in workloads.iter().enumerate() {
        w.calls.iter().for_each(|to| callers.entry(*to).or_default().push(n));
        w.mounts.iter().for_each(|of| mounted.entry(*of).or_default().push(n));
    }
    let mut out = Together { volumes: BTreeSet::from([volume]), ..Together::default() };
    let mut next = mounted.get(&volume).cloned().unwrap_or_default();
    while let Some(at) = next.pop() {
        let Some(w) = workloads.get(at).filter(|_| out.workloads.insert(at)) else { continue };
        next.extend(w.calls.iter().chain(callers.get(&at).into_iter().flatten()));
        for of in w.mounts.iter().filter(|of| out.volumes.insert(**of)) {
            next.extend(mounted.get(of).into_iter().flatten());
        }
    }
    out
}

/// Where a volume's data is, for a run on one node.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Data {
    /// The store does not hold yet that it was made.
    NotMade,
    Here,
    /// On another node.
    Elsewhere,
    /// Its node says that it is not there any more.
    Lost,
}

/// A volume of the set that a run is ordered for.
#[derive(Clone, Copy, Debug)]
pub struct Candidate {
    /// It declares that it is backed up.
    pub on: bool,
    pub data: Data,
    /// A workload mounts it.
    pub mounted: bool,
    /// Every one that does is held.
    pub held: bool,
    /// When a run that it was in was ordered last, on the running clock.
    pub last_ms: i64,
}

/// Why a volume of the set is not in a run.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LeftOut {
    Off,
    Held,
    Unmounted,
    NotMade,
    Lost,
    OtherNode,
    TooMany,
}

impl LeftOut {
    /// As a run's record has it.
    pub fn word(self) -> &'static str {
        match self {
            LeftOut::Off => "off",
            LeftOut::Held => "held",
            LeftOut::Unmounted => "unmounted",
            LeftOut::NotMade => "not-made",
            LeftOut::Lost => "lost",
            LeftOut::OtherNode => "other-node",
            LeftOut::TooMany => "too-many",
        }
    }
}

/// Why no run takes this volume now. None: one may.
pub fn left_out(c: &Candidate) -> Option<LeftOut> {
    match c.data {
        _ if !c.on => Some(LeftOut::Off),
        Data::Lost => Some(LeftOut::Lost),
        Data::NotMade => Some(LeftOut::NotMade),
        Data::Here | Data::Elsewhere if !c.mounted => Some(LeftOut::Unmounted),
        Data::Here | Data::Elsewhere if c.held => Some(LeftOut::Held),
        Data::Elsewhere => Some(LeftOut::OtherNode),
        Data::Here => None,
    }
}

/// The volumes of a run, and those of the set that are left out of it, each by its place. `lead` is the
/// one that orders. Of more than [`MOST`] go those that have waited longest: the others are due still,
/// so that they are in the next run and none is left out for good.
pub fn members(lead: usize, set: &[Candidate]) -> (Vec<usize>, Vec<(usize, LeftOut)>) {
    let (mut go, mut out) = (Vec::new(), Vec::new());
    for (n, c) in set.iter().enumerate() {
        match left_out(c) {
            Some(why) => out.push((n, why)),
            None => go.push(n),
        }
    }
    go.sort_by_key(|n| (*n != lead, set[*n].last_ms, *n));
    out.extend(go.drain(go.len().min(MOST)..).map(|n| (n, LeftOut::TooMany)));
    go.sort_unstable();
    out.sort_unstable_by_key(|(n, _)| *n);
    (go, out)
}

/// What the store holds of a volume's runs, on the running clock.
#[derive(Clone, Copy, Debug)]
pub struct Runs {
    /// As it is declared.
    pub period: i64,
    /// When the last was ordered. 0: none was, or the next is due whenever that was.
    pub last_ms: i64,
    /// When the last ended.
    pub ended_ms: i64,
    /// How many in a row have failed.
    pub failures: i64,
    /// Since when it has no newer good backup: when its newest was made, or since it waits for one.
    pub newest_ms: i64,
}

/// When the next run is due for a volume. After one that failed that is a while after its end, twice as
/// long after each in a row, and never longer than the period.
pub fn due(r: &Runs, times: &Times) -> i64 {
    let period = times.of(r.period);
    if r.last_ms == 0 {
        return 0;
    }
    if r.failures == 0 {
        return r.last_ms.saturating_add(period);
    }
    let doubled = u32::try_from(r.failures - 1).unwrap_or(u32::MAX).min(16);
    r.ended_ms.saturating_add(times.backup_again.saturating_mul(1 << doubled).min(period))
}

/// When a volume has had no good backup for two periods. At one it would be told of between any two runs.
pub fn late(r: &Runs, times: &Times) -> i64 {
    r.newest_ms.saturating_add(times.of(r.period).saturating_mul(2))
}

/// The part of a repository that the next run reads back, `n` of `of`: all of it in a month of runs, and
/// all of a small one in each. `before` is the last that was read, and `sent` what the last run added to
/// the `bytes` that the volume held.
pub fn part(before: Option<(i64, i64)>, bytes: i64, sent: i64, period: i64) -> (i64, i64) {
    let runs = (MONTH / period.max(1)).clamp(1, PARTS);
    // One that changes much is large by the end of the month, however little it holds.
    let of = if bytes.saturating_add(sent.saturating_mul(runs)) < SMALL { 1 } else { runs };
    // Where the count is another than before, it goes on from as far as it had come.
    let past = before.filter(|(n, of)| (1..=*of).contains(n) && *of <= PARTS).map_or(0, |(n, was)| n * of / was);
    (past % of + 1, of)
}

/// Why a run or a member of it failed, as its record has it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Why {
    TargetUnreachable,
    TargetRefused,
    HistoryGone,
    NoRoom,
    SnapshotFull,
    NotFrozen,
    Cut,
    Unreadable,
    CheckFailed,
    Time,
    /// Its node could not carry it out, for a reason that is the node's own.
    NodeFailed,
}

impl Why {
    pub fn word(self) -> &'static str {
        match self {
            Why::TargetUnreachable => "target-unreachable",
            Why::TargetRefused => "target-refused",
            Why::HistoryGone => "history-gone",
            Why::NoRoom => "no-room",
            Why::SnapshotFull => "snapshot-full",
            Why::NotFrozen => "not-frozen",
            Why::Cut => "cut",
            Why::Unreadable => "unreadable",
            Why::CheckFailed => "check-failed",
            Why::Time => "time",
            Why::NodeFailed => "node-failed",
        }
    }
}

/// What became of one volume in a run. `G` is what is known of a good backup.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Ended<G> {
    Good(G),
    Failed(Why),
}

/// What a node says of a run.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Said<G> {
    /// Nothing yet, or that it goes on.
    Nothing,
    /// By volume. The instant is so long after the order.
    Ended { after_ms: i64, members: Vec<([u8; 16], Ended<G>)> },
    Failed(Why),
}

/// A run in flight.
#[derive(Clone, Debug)]
pub struct Flight<G> {
    pub ordered_ms: i64,
    pub said: Said<G>,
    /// Its node was removed.
    pub removed: bool,
    /// What it was ordered for is no more.
    pub withdrawn: bool,
}

/// What a run in flight comes to.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Comes<G> {
    /// Nothing yet. It is cut off at this time on the running clock.
    Goes { until: i64 },
    /// What the node said, or what stands for it.
    Ends(Said<G>),
    /// It counts as no failure, and another may be ordered at once.
    Withdrawn,
}

/// What its node said of a run counts first: a backup that is at the target is one, whatever has changed
/// since. A run is not cut off by its period, or a first one that takes longer would never end.
pub fn comes<G: Clone>(f: &Flight<G>, running: i64, times: &Times) -> Comes<G> {
    let until = f.ordered_ms.saturating_add(times.run_deadline);
    match &f.said {
        said @ (Said::Ended { .. } | Said::Failed(_)) => Comes::Ends(said.clone()),
        Said::Nothing if f.withdrawn => Comes::Withdrawn,
        Said::Nothing if f.removed => Comes::Ends(Said::Failed(Why::Cut)),
        Said::Nothing if until <= running => Comes::Ends(Said::Failed(Why::Time)),
        Said::Nothing => Comes::Goes { until },
    }
}

/// The state of a run that has ended.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum State {
    Good,
    /// Of some volumes there is a backup, and of others there is none.
    Partial,
    Failed,
}

impl State {
    pub fn word(self) -> &'static str {
        match self {
            State::Good => "good",
            State::Partial => "partial",
            State::Failed => "failed",
        }
    }
}

/// What became of each volume that a run's record names, in its order: of no other, whatever the node
/// says. One that the node says nothing of has no backup.
pub fn each<G: Clone>(named: &[[u8; 16]], said: &Said<G>) -> (State, Vec<Ended<G>>) {
    let of = |volume: &[u8; 16]| match said {
        Said::Ended { members, .. } => members.iter().find(|(v, _)| v == volume).map_or(Ended::Failed(Why::Cut), |(_, end)| end.clone()),
        Said::Failed(why) => Ended::Failed(*why),
        Said::Nothing => Ended::Failed(Why::Cut),
    };
    let ends: Vec<Ended<G>> = named.iter().map(of).collect();
    let good = ends.iter().filter(|e| matches!(e, Ended::Good(_))).count();
    let state = match good {
        0 => State::Failed,
        n if n == ends.len() => State::Good,
        _ => State::Partial,
    };
    (state, ends)
}

/// The instant of a run, by the control plane's wall clock: so long after the order as the node counted
/// on a clock of its own. One that lies past now is wrong, and the order's own time is never too late.
pub fn instant(ordered_at: i64, said: &Said<impl Clone>, wall: i64) -> i64 {
    let Said::Ended { after_ms, .. } = said else { return 0 };
    let at = ordered_at.saturating_add(*after_ms);
    if (ordered_at..=wall).contains(&at) { at } else { ordered_at }
}

// ---- The choice of a restore. ----

/// A run that has ended, as a restore looks at it: its instant, and the names of the volumes that it has
/// a good backup of.
#[derive(Clone, Debug)]
pub struct Past<'a> {
    pub instant: i64,
    pub good: BTreeSet<&'a str>,
}

/// Where the volumes of a restore come from, each run by its place in the list.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Choice {
    /// All of them from one run, and so from one instant.
    One(usize),
    /// Each from its own newest good run, which is not one instant. None: it has none.
    Each(Vec<Option<usize>>),
}

/// Chooses for all of the volumes at once, and is the one place that does: the newest run at or before a
/// time that has every one of them, though a newer one may have some.
pub fn choose(volumes: &[&str], runs: &[Past<'_>], at: i64) -> Choice {
    let newest = |of: &[&str]| {
        let has = |r: &Past<'_>| r.instant <= at && of.iter().all(|name| r.good.contains(name));
        runs.iter().enumerate().filter(|(_, r)| has(r)).max_by_key(|(n, r)| (r.instant, *n)).map(|(n, _)| n)
    };
    match newest(volumes) {
        Some(run) => Choice::One(run),
        None => Choice::Each(volumes.iter().map(|name| newest(&[name])).collect()),
    }
}
