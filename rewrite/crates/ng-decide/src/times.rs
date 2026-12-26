//! The lengths of time controllers decide by, in milliseconds of the running clock.

use alloc::format;
use alloc::string::String;

/// All of them are shorter by one number, so that each keeps its proportion to the others in a
/// test that cannot wait for hours.
#[derive(Clone, Copy, Debug)]
pub struct Times {
    /// The wait before a generation that follows a failure: doubling from the first to the last.
    pub backoff_first: i64,
    pub backoff_last: i64,
    /// How long an instance is ready before its failures in a row are forgotten.
    pub reset_after: i64,
    /// Ready for this long converges an outcome.
    pub settle: i64,
    /// An outcome that has not converged by then has failed.
    pub progress_deadline: i64,
    /// How long nothing is heard of a node before that is said of what it runs, after its session
    /// is over and after a start of the control plane. A node's agent tries again within half.
    pub silent_after: i64,
    /// How long after its last child was ended for memory a workload has that problem.
    pub child_oom: i64,
    /// How long the node of a deleted volume keeps its data.
    pub aside: i64,
    /// How long it keeps what a restore replaced, however little room its volume group has.
    pub way_back: i64,
    /// After this long a workload's diagnoses may change once more.
    pub damp_refill: i64,
    /// The wait after a run of backups that failed, doubling after each in a row.
    pub backup_again: i64,
    /// A run of backups that has not ended by then has failed.
    pub run_deadline: i64,
    shorter: i64,
}

impl Times {
    pub fn shorter_by(n: u32) -> Times {
        let n = i64::from(n.max(1));
        let of = |ms: i64| (ms / n).max(1);
        Times {
            backoff_first: of(5_000),
            backoff_last: of(300_000),
            reset_after: of(600_000),
            settle: of(10_000),
            progress_deadline: of(600_000),
            silent_after: of(30_000),
            child_oom: of(600_000),
            aside: of(7 * 86_400_000),
            way_back: of(86_400_000),
            damp_refill: of(100_000),
            backup_again: of(300_000),
            run_deadline: of(86_400_000),
            shorter: n,
        }
    }

    /// A length of time that is declared, as it is waited for.
    pub fn of(&self, declared: i64) -> i64 {
        (declared / self.shorter).max(1)
    }
}

/// A length of time for a reason, in the largest unit that it is a whole number of.
pub(crate) fn said(ms: i64) -> String {
    match ms {
        1.. if ms % 60_000 == 0 => format!("{} min", ms / 60_000),
        _ if ms % 1_000 == 0 => format!("{} s", ms / 1_000),
        _ => format!("{ms} ms"),
    }
}
