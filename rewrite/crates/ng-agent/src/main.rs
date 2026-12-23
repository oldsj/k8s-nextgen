//! The program `ng-agent`, a node's agent (ADR 0032): makes the node match its assignment set. It
//! runs as root and has no async runtime: one thread owns the link, one the connection for contents,
//! one the gateway, one the resolver, one worker each instance, and `poll` watches file descriptors.
//! It opens the ports of the gateway and the resolver and hands them on, and reads nothing from them.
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
mod reach;
mod resolver;
mod secrets;
mod wake;
mod worker;

use bulk::Bulk;
use edge::Edge;
use identity::Identity;
use images::Images;
use ng_model::Id;
use ng_nodeproto::v1::ExecId;
use ng_sandbox::{Aside, Dirs, Found, Machine};
// Its first call comes with volumes (B9).
use ng_volume as _;
use node::{Node, Stores};
use rustix::fs::{FlockOperation, flock};
use rustix::io::Errno;
use rustix::process::{DumpableBehavior, set_dumpable_behavior};
use resolver::Resolver;
use secrets::Secrets;
use std::collections::BTreeMap;
use std::fs::File;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::Arc;
use std::time::{Duration, Instant};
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

/// How long an agent waits for the state's lock before it says so, and then each time.
const SAID_AFTER: Duration = Duration::from_secs(2);
const SAID_EACH: Duration = Duration::from_secs(10);

/// One agent on a machine. Another waits here until the first has gone, and with it every tool that it
/// had started and that still changes the machine: `mount`, `ip`, `nft` and `mkfs.ext4` hold this file
/// too. They can write nothing in it, and each has a minute.
fn only_one(state: &Path) -> Result<File, String> {
    let path = state.join("lock");
    let not = |e: &dyn std::fmt::Display| format!("the state's lock: {e}");
    let lock = File::create(&path).and_then(|_| File::open(&path)).map_err(|e| not(&e))?;
    let mut say_at = Instant::now() + SAID_AFTER;
    loop {
        match flock(&lock, FlockOperation::NonBlockingLockExclusive) {
            Ok(()) => return Ok(lock),
            Err(Errno::WOULDBLOCK) => {}
            Err(e) => return Err(not(&e)),
        }
        if say_at <= Instant::now() {
            eprintln!("ng-agent: waits for {}, which is open in {}", path.display(), open_in(&path));
            say_at = Instant::now() + SAID_EACH;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
}

/// The other processes that have this file open, for a person.
fn open_in(path: &Path) -> String {
    let path = std::fs::canonicalize(path).unwrap_or_else(|_| path.to_owned());
    let all = std::fs::read_dir("/proc").into_iter().flatten().flatten();
    let other = all.filter_map(|p| p.file_name().to_str()?.parse::<u32>().ok()).filter(|p| *p != std::process::id());
    // By the links' own words: to follow one could wait for a disk that does not answer.
    let has_it = |p: &u32| {
        let files = std::fs::read_dir(format!("/proc/{p}/fd")).into_iter().flatten().flatten();
        files.filter_map(|f| std::fs::read_link(f.path()).ok()).any(|to| to == path)
    };
    let name = |p| format!("{} ({p})", std::fs::read_to_string(format!("/proc/{p}/comm")).unwrap_or_default().trim_end());
    let found: Vec<String> = other.filter(has_it).map(name).collect();
    if found.is_empty() { "no process that can be seen".to_owned() } else { found.join(", ") }
}

/// What the machine has of one instance.
#[derive(Default)]
struct Here {
    found: Vec<Found>,
    /// Those set aside, each with its generation and why.
    aside: Vec<(ExecId, u64, String)>,
}

/// What the machine runs already, by instance.
fn found(node: &Node) -> Result<BTreeMap<Id, Here>, String> {
    let mut by_instance: BTreeMap<Id, Here> = BTreeMap::new();
    if cfg!(feature = "break-adopt") {
        return Ok(by_instance);
    }
    let Machine { executions, unread, aside, strange } = ng_sandbox::found(&node.dirs).map_err(|e| format!("{e:?}"))?;
    let hex = |id: ExecId| id.0.0.iter().map(|b| format!("{b:02x}")).collect::<String>();
    for (id, why) in unread {
        eprintln!("ng-agent: execution {} was stopped and its record removed, since this release cannot read it: {why}", hex(id));
    }
    for (name, why) in strange {
        eprintln!("ng-agent: {name:?} stays among the executions, and is none: {why}");
    }
    for f in executions {
        node.hold_range(f.id, Some(f.range));
        by_instance.entry(f.asked.id).or_default().found.push(f);
    }
    for Aside { id, of, why } in aside {
        eprintln!("ng-agent: execution {} is set aside: {why}", hex(id));
        node.hold_range(id, of.map(|(_, _, range)| range));
        // One that may be any instance's has a worker of its own, which removes it.
        let (instance, generation, _) = of.map_or((id.0, 0, None), |(i, g, r)| (i, g, Some(r)));
        by_instance.entry(instance).or_default().aside.push((id, generation, why));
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
    ng_sandbox::make_folders(&dirs, facts::memory()?.offered).map_err(fault)?;
    let only = only_one(&dirs.state)?;
    let features: Vec<&str> = [("break-adopt", cfg!(feature = "break-adopt")), ("break-right", cfg!(feature = "break-right"))]
        .into_iter()
        .filter_map(|(name, on)| on.then_some(name))
        .collect();
    let identity = Identity::open(&dirs.state, join.as_deref())?;
    println!("ng-agent: node {} of {}, features {features:?}", identity.node(), identity.server());
    let boot = std::fs::read_to_string("/proc/sys/kernel/random/boot_id").map_err(|e| format!("the machine's boot: {e}"))?;
    let boot: Id = serde_json::from_value(boot.trim().replace('-', "").into()).map_err(|e| format!("the machine's boot: {e}"))?;

    let (waker, edge_waker, names_waker) = (Waker::new()?, Waker::new()?, Waker::new()?);
    let node = Arc::new(Node::new(dirs, only, identity.network(), waker.clone(), edge_waker.clone(), names_waker.clone()));
    let found = found(&node)?;
    let stores = Arc::new(Stores {
        images: Arc::new(Images::new(&node.dirs).map_err(|e| format!("the images: {e}"))?),
        bulk: Bulk::new(&node.dirs)?,
        secrets: Secrets::new(&node.dirs).map_err(|e| format!("the secrets: {e}"))?,
    });
    // Until a set comes, the node goes by the records.
    node.asks(found.iter().filter_map(|(id, here)| Some((*id, worker::recorded(&here.found)?.generation))).collect());
    let live = found.values().flat_map(|here| {
        let receiver = worker::receiver(&here.found);
        here.found.iter().filter(|f| f.running.is_some()).map(move |f| (f, receiver == Some(f.id)))
    });
    node.take_back(live.map(|(f, receives)| node::attached(f.id, &f.asked, f.range, receives))).map_err(fault)?;
    let mut workers = BTreeMap::new();
    for (instance, here) in found {
        workers.insert(instance, worker::start(instance, Arc::clone(&node), Arc::clone(&stores), here.found, here.aside)?);
    }
    let edge = Edge::start(Arc::clone(&node), edge_waker)?;
    let resolver = Resolver::start(Arc::clone(&node), names_waker)?;
    let refusal = link::Link::new(identity, node, stores, edge, resolver, waker, identity::fresh()?, boot, workers).run()?;
    eprintln!("ng-agent: this machine is no node any more: {refusal:?}; nothing runs here");
    Ok(ExitCode::from(3))
}

fn main() -> ExitCode {
    run().unwrap_or_else(|e| {
        eprintln!("ng-agent: {e}");
        ExitCode::FAILURE
    })
}
