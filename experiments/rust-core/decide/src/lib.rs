//! A controller's function, pure by type (ADR 0030).
//!
//! This crate has no standard library and no dependencies. So, unless an author adds
//! `extern crate std` or a dependency (see `demo-escape` below, and the check in
//! core/tests/decide_has_no_deps.rs):
//!
//! - there is no clock, no file, no socket and no thread to reach: `std` is not linked, and
//!   `core` and `alloc` have none of them;
//! - there is no store to write: the store lives in another crate this one cannot name;
//! - the function's inputs come by shared reference, and the input types hold plain data
//!   with no cell, lock or atomic inside, so the function cannot change them;
//! - `unsafe` is forbidden, so no foreign call (a C clock) and no cast of `&` to `&mut`.
//!
//! Its result is a value: a decision, nothing to do, or a wait, with the observations it read.
//! Only the runtime, outside this crate, writes anything.
#![no_std]
#![forbid(unsafe_code)]

extern crate alloc;

use alloc::vec::Vec;

#[cfg(feature = "demo-escape")]
extern crate std;

/// Running time in milliseconds, as the runtime hands it in. Never read from a clock here.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Ms(pub i64);

/// The decision budget's rule, ported line for line from the first build's
/// `internal/controllers/hold.go`, `budgetEnd`. `b` is the decisions in hand and `refill` the
/// time one more takes. `have`, `newest` and `nth` are what the store holds: how many of the
/// controller's decisions about the object it read (at most b), and the running times of the
/// newest and of the bth newest. It says whether a decision is held at `now`, and until when.
/// `until` is 0 when the rule does not apply, as in Go.
pub fn budget_end(b: i64, refill: Ms, have: usize, newest: Ms, nth: Ms, now: Ms) -> (Ms, bool) {
    if b < 1 || refill.0 <= 0 || have < 2 {
        return (Ms(0), false); // fewer than b decisions in the store
    }
    let until = Ms((newest.0 + refill.0).min(nth.0 + b * refill.0));
    (until, now < until)
}

/// The fields of a workload this function declared it reads, at one log index. The runtime
/// builds this value from the store; a field not declared is not here, so it cannot be read.
#[derive(Debug)]
pub struct WorkloadView {
    pub index: u64,
    pub revision: u64,
    pub held: bool,
}

/// What the node last said about the workload's instance, as delivered. Not read again.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InstanceReport {
    None,
    Running { generation: u64, revision: u64 },
    Ended { generation: u64, revision: u64 },
}

/// The due times and stored decision times the function may use. `now` is the running time of
/// the invocation, fixed by the runtime before the call.
#[derive(Debug)]
pub struct Due {
    pub now: Ms,
    pub budget: i64,
    pub refill: Ms,
    pub have: usize,
    pub newest: Ms,
    pub nth: Ms,
}

/// The decision the runtime will propose. It writes it; this crate cannot.
#[derive(Debug, PartialEq, Eq)]
pub enum Decision {
    Start { generation: u64, revision: u64 },
}

#[derive(Debug, PartialEq, Eq)]
pub enum WaitOn {
    Read(&'static str),
    Observation(&'static str),
    DueTime(Ms),
}

#[derive(Debug, PartialEq, Eq)]
pub enum Answer {
    Decide(Decision),
    Nothing(&'static str),
    Wait(WaitOn),
}

/// The function's whole result: the answer and the observations it read, so the runtime knows
/// which reports invoke it next.
#[derive(Debug)]
pub struct Result {
    pub answer: Answer,
    pub observed: Vec<&'static str>,
}

/// Whether a workload needs a new generation, as a function of one view, one report and the
/// due times. A small stand-in for the instances controller; the budget rule in it is the real
/// one, ported above.
pub fn decide_start(view: &WorkloadView, report: &InstanceReport, due: &Due) -> Result {
    let mut observed = Vec::new();
    if view.held {
        return Result { answer: Answer::Wait(WaitOn::Read("workload.hold")), observed };
    }
    observed.push("instance.state");
    let next = match *report {
        InstanceReport::Running { revision, .. } if revision == view.revision => {
            return Result { answer: Answer::Nothing("the current revision runs"), observed };
        }
        InstanceReport::None => 0,
        InstanceReport::Running { generation, .. } | InstanceReport::Ended { generation, .. } => {
            generation + 1
        }
    };
    let (until, held) = budget_end(due.budget, due.refill, due.have, due.newest, due.nth, due.now);
    if held {
        return Result { answer: Answer::Wait(WaitOn::DueTime(until)), observed };
    }

    #[cfg(feature = "demo-store-write")]
    {
        // Mistake 1a: change what was read. The view came by shared reference.
        view.revision = view.revision + 1;
    }

    #[cfg(feature = "demo-store-crate")]
    {
        // Mistake 1b: reach the store. It is in a crate this one cannot name.
        rust_core::store::MemStore::new();
    }

    #[cfg(feature = "demo-clock")]
    {
        // Mistake 2: read the clock. There is no `std` here to read it from.
        let _now = std::time::Instant::now();
    }

    #[cfg(feature = "demo-escape")]
    {
        // What a determined author can still do: `extern crate std` above, and then the clock
        // reads. This compiles. Only a check outside the compiler finds it.
        let _now = std::time::Instant::now();
    }

    Result {
        answer: Answer::Decide(Decision::Start { generation: next, revision: view.revision }),
        observed,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn due(now: i64) -> Due {
        Due { now: Ms(now), budget: 20, refill: Ms(30_000), have: 20, newest: Ms(10_000), nth: Ms(0) }
    }

    #[test]
    fn held_by_budget_waits_on_its_due_time() {
        let v = WorkloadView { index: 7, revision: 3, held: false };
        let r = decide_start(&v, &InstanceReport::Ended { generation: 2, revision: 2 }, &due(20_000));
        assert_eq!(r.answer, Answer::Wait(WaitOn::DueTime(Ms(40_000))));
        let r = decide_start(&v, &InstanceReport::Ended { generation: 2, revision: 2 }, &due(40_000));
        assert_eq!(r.answer, Answer::Decide(Decision::Start { generation: 3, revision: 3 }));
    }

    #[test]
    fn same_inputs_same_answer() {
        let v = WorkloadView { index: 7, revision: 3, held: false };
        let a = decide_start(&v, &InstanceReport::None, &due(5));
        let b = decide_start(&v, &InstanceReport::None, &due(5));
        assert_eq!(a.answer, b.answer);
    }
}
