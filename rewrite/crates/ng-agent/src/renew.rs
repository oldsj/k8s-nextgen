//! What runs on another runtime than this node's own is started again on its own (ADR 0020), after a
//! raise to a bundle with another one. One instance after the other, each asked to end as a drain asks
//! it: its end is told as its machine's, so the control plane counts nothing against it and places its
//! next generation at once, which starts on the present runtime. The next one's turn comes once that one
//! is as it was before. If it does not come back, nothing else is touched until an agent starts again.
//!
//! A job is left to end by itself. An agent that is cut off in between begins anew, by the records.

use crate::node::{Node, Runs};
use crate::worker::{Handle, Order};
use ng_model::Id;
use ng_nodeproto::v1::{Item, ItemId, Lifecycle};
use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

/// How long one has to come back, after its grace.
const BACK_WITHIN: Duration = Duration::from_secs(120);
/// One that has run for less counts an end with its machine as a failure (`worker.rs`).
const SETTLED: Duration = Duration::from_secs(10);
/// The word in the agent's environment that keeps this from being done.
const SETTING: &str = "NEXTGEN_RENEW";

enum State {
    Next,
    /// This one was asked to end, at this generation.
    Waits { instance: Id, generation: u64, was_ready: bool, until: Instant },
    /// One did not come back.
    Stopped,
}

pub struct Renewal {
    state: State,
    /// None: whoever keeps the machine does not want it.
    own: Option<PathBuf>,
}

impl Renewal {
    /// `own`: the runtime that this agent starts instances with.
    pub fn new(own: PathBuf) -> Renewal {
        let off = std::env::var_os(SETTING).is_some_and(|v| v == "no");
        Renewal { state: State::Next, own: (!off).then_some(own) }
    }

    /// Goes on with it. The link calls this in a session, each time that something was said or came.
    pub fn go_on(&mut self, node: &Node, set: &BTreeMap<ItemId, Item>, workers: &BTreeMap<Id, Handle>) {
        let Some(own) = &self.own else { return };
        let runs = node.running();
        match self.state {
            State::Stopped => {}
            State::Waits { instance, generation, was_ready, until } => {
                let is_back = |r: &Runs| r.instance == instance && r.generation > generation && (r.ready || !was_ready);
                if !set.contains_key(&ItemId::Instance(instance)) || runs.iter().any(is_back) {
                    self.state = State::Next;
                } else if until <= Instant::now() {
                    eprintln!("ng-agent: instance {} did not come back on this node's runtime: nothing else is started again for it until this agent starts next", name(instance));
                    self.state = State::Stopped;
                }
            }
            State::Next => {
                let Some((r, grace)) = next(&runs, own, set) else { return };
                let Some(worker) = workers.get(&r.instance) else { return };
                eprintln!("ng-agent: instance {} runs on another runtime than this node's own: it is started again", name(r.instance));
                worker.tell(Order::Renew(r.exec));
                self.state = State::Waits { instance: r.instance, generation: r.generation, was_ready: r.ready, until: Instant::now() + grace + BACK_WITHIN };
            }
        }
    }
}

fn name(instance: Id) -> String {
    instance.0.iter().map(|b| format!("{b:02x}")).collect()
}

/// The next one, with its grace: first those that nothing on this node calls, and last those that the
/// gateway calls.
fn next<'a>(runs: &'a [Runs], own: &Path, set: &BTreeMap<ItemId, Item>) -> Option<(&'a Runs, Duration)> {
    let (mut called, mut routed) = (BTreeSet::new(), BTreeSet::new());
    for item in set.values() {
        match item {
            Item::Call(c) => called.extend(c.at.iter().map(|c| c.instance)),
            Item::Route(r) => routed.extend(r.backends.iter().map(|b| b.instance)),
            Item::Instance(_) | Item::Volume(_) | Item::SecretVersion(_) | Item::Gateway(_) | Item::Certificate(_) | Item::SignIn(_) | Item::LiveSignIn(_) | Item::Backup(_) => {}
        }
    }
    let old = runs.iter().filter(|r| r.runtime != own && r.since.elapsed() >= SETTLED);
    let asked = old.filter_map(|r| match set.get(&ItemId::Instance(r.instance)) {
        Some(Item::Instance(i)) if i.generation == r.generation && i.lifecycle == Lifecycle::Service => Some((r, Duration::from_millis(i.stop_grace_ms.into()))),
        _ => None,
    });
    asked.min_by_key(|(r, _)| (routed.contains(&r.instance), called.contains(&r.instance), r.instance))
}
