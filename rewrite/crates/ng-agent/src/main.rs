//! The program `ng-agent`, a node's agent (ADR 0032): makes the node match its assignment set. It
//! runs as root and has no async runtime: one thread owns the link, one the connection for contents,
//! one the gateway, one worker each instance, and `poll` watches file descriptors. It opens the
//! gateway's ports and hands them on, and reads nothing from them.
//!
//! ```text
//! ng-agent --state DIR --run DIR --programs DIR [--join FILE]
//! ```
//!
//! `--state` is kept over a restart of the machine and `--run` is not. `--programs` holds `runsc`,
//! its helpers, `ng-super`, `ng-fetch`, `mkfs.erofs` and `ng-edge`, where every user may start them.
//! `--join` is read once, on a machine that is no node yet.
//!
//! What runs is taken back before anything else: the executions of an agent before this one go on
//! as they are, and are watched, stopped and reported as if this one had started them.
#![forbid(unsafe_code)]

mod bulk;
mod confined;
mod edge;
mod facts;
mod identity;
mod images;
mod link;
mod node;
mod secrets;
mod wake;
mod worker;

use bulk::Bulk;
use edge::Edge;
use identity::Identity;
use images::Images;
use ng_model::Id;
use ng_nodenet::Attached;
use ng_sandbox::{Dirs, Found, Machine};
// Its first call comes with volumes (B9).
use ng_volume as _;
use node::{Node, Stores};
use rustix::fs::{FlockOperation, flock};
use rustix::process::{DumpableBehavior, set_dumpable_behavior};
use secrets::Secrets;
use std::collections::BTreeMap;
use std::fs::File;
use std::path::PathBuf;
use std::process::ExitCode;
use std::sync::Arc;
use wake::Waker;

const USAGE: &str = "usage: ng-agent --state DIR --run DIR --programs DIR [--join FILE]";

fn parse() -> Result<(Dirs, Option<PathBuf>), String> {
    let (mut state, mut run, mut programs, mut join) = (None, None, None, None);
    let mut args = std::env::args_os().skip(1);
    while let Some(a) = args.next() {
        let to = match a.to_str() {
            Some("--state") => &mut state,
            Some("--run") => &mut run,
            Some("--programs") => &mut programs,
            Some("--join") => &mut join,
            Some(_) | None => return Err(format!("unknown argument {a:?}\n{USAGE}")),
        };
        *to = Some(PathBuf::from(args.next().ok_or_else(|| format!("{a:?} needs a value\n{USAGE}"))?));
    }
    let need = |v: Option<PathBuf>, name| v.ok_or_else(|| format!("{name} is required\n{USAGE}"));
    Ok((Dirs { state: need(state, "--state")?, run: need(run, "--run")?, programs: need(programs, "--programs")? }, join))
}

/// What the machine runs already, by instance.
fn found(dirs: &Dirs) -> Result<BTreeMap<Id, Vec<Found>>, String> {
    let mut by_instance: BTreeMap<Id, Vec<Found>> = BTreeMap::new();
    if cfg!(feature = "break-adopt") {
        return Ok(by_instance);
    }
    let Machine { executions, unread } = ng_sandbox::found(dirs).map_err(|e| format!("{e:?}"))?;
    for (id, why) in unread {
        let id: String = id.0.0.iter().map(|b| format!("{b:02x}")).collect();
        eprintln!("ng-agent: execution {id} was stopped and its record removed, since this release cannot read it: {why}");
    }
    for f in executions {
        by_instance.entry(f.asked.id).or_default().push(f);
    }
    Ok(by_instance)
}

fn run() -> Result<ExitCode, String> {
    if std::env::args_os().nth(1).is_some_and(|a| a == confined::WORD) {
        let Err(why) = confined::enter(std::env::args_os().skip(2));
        return Err(why);
    }
    let (dirs, join) = parse()?;
    // It holds secrets and the node's key: no core file, and no other process reads its memory.
    set_dumpable_behavior(DumpableBehavior::NotDumpable).map_err(|e| format!("closing its memory to others: {e}"))?;
    let fault = |e| format!("{e:?}");
    ng_sandbox::make_folders(&dirs).map_err(fault)?;
    // One agent on a machine. Another waits here until the first has gone, and with it every tool that
    // it had started and that still changes the machine: `mount`, `ip`, `nft` and `mkfs.ext4` hold
    // this file too. They can write nothing in it.
    let lock = dirs.state.join("lock");
    let only = File::create(&lock).and_then(|_| File::open(&lock)).map_err(|e| format!("the state's lock: {e}"))?;
    flock(&only, FlockOperation::LockExclusive).map_err(|e| format!("the state's lock: {e}"))?;
    let features: &[&str] = if cfg!(feature = "break-adopt") { &["break-adopt"] } else { &[] };
    let identity = Identity::open(&dirs.state, join.as_deref())?;
    println!("ng-agent: node {} of {}, features {features:?}", identity.node(), identity.server());
    let boot = std::fs::read_to_string("/proc/sys/kernel/random/boot_id").map_err(|e| format!("the machine's boot: {e}"))?;
    let boot: Id = serde_json::from_value(boot.trim().replace('-', "").into()).map_err(|e| format!("the machine's boot: {e}"))?;

    let (waker, edge_waker) = (Waker::new()?, Waker::new()?);
    let node = Arc::new(Node::new(dirs, only, identity.network(), waker.clone(), edge_waker.clone()));
    let found = found(&node.dirs)?;
    let stores = Arc::new(Stores {
        images: Arc::new(Images::new(&node.dirs).map_err(|e| format!("the images: {e}"))?),
        bulk: Bulk::new(&node.dirs)?,
        secrets: Secrets::new(&node.dirs).map_err(|e| format!("the secrets: {e}"))?,
    });
    // Until a set comes, the node goes by the records.
    node.asks(found.iter().filter_map(|(id, all)| Some((*id, worker::recorded(all)?.generation))).collect());
    for f in found.values().flatten() {
        node.hold_range(f.id, f.range);
    }
    let live = found.values().flat_map(|all| {
        let receiver = worker::receiver(all);
        all.iter().filter(|f| f.running.is_some()).map(move |f| (f, receiver == Some(f.id)))
    });
    node.take_back(live.map(|(f, receives)| Attached { exec: f.id, instance: f.asked.id, address: f.asked.address, receives })).map_err(fault)?;
    let mut workers = BTreeMap::new();
    for (instance, executions) in found {
        workers.insert(instance, worker::start(instance, Arc::clone(&node), Arc::clone(&stores), executions)?);
    }
    let edge = Edge::start(Arc::clone(&node), edge_waker)?;
    let refusal = link::Link::new(identity, node, stores, edge, waker, identity::fresh()?, boot, workers).run()?;
    eprintln!("ng-agent: this machine is no node any more: {refusal:?}; nothing runs here");
    Ok(ExitCode::from(3))
}

fn main() -> ExitCode {
    run().unwrap_or_else(|e| {
        eprintln!("ng-agent: {e}");
        ExitCode::FAILURE
    })
}
