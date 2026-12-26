//! The program `ng-agent`, a node's agent (ADR 0032): makes the node match its assignment set. It
//! runs as root and has no async runtime: one thread owns the link, one the connection for contents,
//! one each the gateway, the relay, the resolver and the volumes, one worker each instance, and `poll`
//! watches file descriptors. It opens the ports of the gateway, the relay and the resolver, hands them
//! on, and reads nothing that comes in there. What the programs themselves say it reads, as typed
//! messages: the gateway's change what it reports, and the resolver's can have it open an address that
//! a declared name came to (T13 in the plan).
//!
//! ```text
//! ng-agent --state DIR --run DIR --programs DIR [--group NAME] [--join FILE]
//! ng-agent volume-group --state DIR --group NAME --on DISK|file:SIZE [--read-whole] [--look]
//! ng-agent drain --state DIR --run DIR --programs DIR [--group NAME]
//! ng-agent freeze|thaw ...
//! ```
//!
//! `--state` is kept over a restart of the machine and `--run` is not. `--programs` holds `ng-fetch`,
//! `mkfs.erofs`, `ng-edge` and `restic`, where every user may start them. `runsc`, its helpers and
//! `ng-super` are there too, or, if it is a bundle's folder, in one of their own (`runtimes.rs`).
//! `--join` is read once, on a machine that is no node yet. `--group` names the volume group that this
//! node keeps volumes in; with none it keeps none. The second form makes that group, on a disk where
//! nothing is found, or on a file in `--state` that the agent attaches itself; with `--look` it says
//! whether it would, and changes nothing. The third ends what
//! this node runs, within each one's time to stop, once its agent has gone. The last two are the
//! agent's own and nobody else's: what holds volumes still for a backup, and what lets them go
//! (`backups.rs`).
//!
//! What runs is taken back before anything else: the executions of an agent before this one go on
//! as they are, and are watched, stopped and reported as if this one had started them.
#![forbid(unsafe_code)]

mod backups;
mod bulk;
mod confined;
mod drain;
mod edge;
mod facts;
mod identity;
mod images;
mod link;
mod node;
mod reach;
mod relay;
mod renew;
mod resolver;
mod runtimes;
mod secrets;
mod volumes;
mod wake;
mod worker;

use backups::Backups;
use bulk::Bulk;
use edge::Edge;
use identity::Identity;
use images::Images;
use ng_model::Id;
use ng_nodeproto::v1::ExecId;
use ng_sandbox::{Aside, Disk, Found, Machine};
use node::{Node, Stores};
use rustix::fs::{FlockOperation, flock};
use rustix::io::Errno;
use rustix::process::{DumpableBehavior, set_dumpable_behavior};
use relay::Relayer;
use renew::Renewal;
use resolver::Resolver;
use secrets::Secrets;
use std::collections::BTreeMap;
use std::ffi::OsString;
use std::fs::{DirBuilder, File};
use std::os::unix::fs::DirBuilderExt;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::Arc;
use std::time::{Duration, Instant};
use volumes::{Holds, Volumes};
use wake::Waker;

const USAGE: &str = "usage: ng-agent --state DIR --run DIR --programs DIR [--group NAME] [--join FILE]
       ng-agent volume-group --state DIR --group NAME --on DISK|file:SIZE [--read-whole] [--look]
       ng-agent drain --state DIR --run DIR --programs DIR [--group NAME]";
/// How it ends on a machine that is no node any more. Its unit starts it no more after that.
const OUT: u8 = 3;
/// The word that has this program make a volume group, and nothing else.
const MAKE_GROUP: &str = "volume-group";
/// The word that has it end what the node runs, with no agent.
const DRAIN: &str = "drain";
/// The words of what holds volumes still for a backup, and of what lets them go.
const FREEZE: &str = "freeze";
const THAW: &str = "thaw";

/// The values of the options named, in that order. Any other argument is refused.
fn parse<const N: usize>(names: [&str; N], args: impl Iterator<Item = OsString>) -> Result<[Option<OsString>; N], String> {
    let mut values = [const { None }; N];
    let mut args = args;
    while let Some(a) = args.next() {
        let n = names.iter().position(|n| a == *n).ok_or_else(|| format!("unknown argument {a:?}\n{USAGE}"))?;
        values[n] = Some(args.next().ok_or_else(|| format!("{a:?} needs a value\n{USAGE}"))?);
    }
    Ok(values)
}

fn need(value: Option<OsString>, name: &str) -> Result<PathBuf, String> {
    value.map(PathBuf::from).ok_or_else(|| format!("{name} is required\n{USAGE}"))
}

/// A volume group's name, as LVM takes one.
fn group(name: OsString) -> Result<String, String> {
    let plain = |n: &String| !n.starts_with(['-', '.']) && (1..=64).contains(&n.len()) && n.bytes().all(|b| b.is_ascii_alphanumeric() || b"+_.-".contains(&b));
    name.into_string().ok().filter(plain).ok_or_else(|| "--group is a name of letters, digits, `+`, `_`, `.` and `-`".to_owned())
}

/// Makes the volume group, and says in words what was read of the disk before. With `--look` it says
/// whether it would, and makes nothing.
fn make_group(mut args: Vec<OsString>) -> Result<String, String> {
    let mut word = |word: &str| args.iter().position(|a| a == word).map(|n| args.remove(n)).is_some();
    let (whole, only_look) = (word("--read-whole"), word("--look"));
    let [state, name, on] = parse(["--state", "--group", "--on"], args.into_iter())?;
    let (state, name) = (need(state, "--state")?, group(need(name, "--group")?.into())?);
    let on = need(on, "--on")?;
    if !only_look {
        // No agent may have made it yet.
        DirBuilder::new().recursive(true).mode(0o700).create(&state).map_err(|e| format!("{}: {e}", state.display()))?;
    }
    let Some(size) = on.to_str().and_then(|on| on.strip_prefix("file:")) else {
        return if only_look { ng_volume::try_group(&name, &on, whole) } else { ng_volume::make_group(&name, &on, whole, &state) };
    };
    let bytes = bytes(size).ok_or_else(|| format!("{size:?} is no size: a number with Mi, Gi or Ti, such as 8Gi\n{USAGE}"))?;
    let file = ng_volume::file(&state);
    let not = |e: &dyn std::fmt::Display| format!("{}: {e}", file.display());
    if !file.exists() {
        // As for all else that takes room there: what the node itself needs stays free.
        let there = state.ancestors().find(|f| f.exists()).unwrap_or(Path::new("/"));
        let disk = Disk::of(there).map_err(|e| not(&e))?;
        disk.has(bytes).map_err(|f| not(&format!("{:?}; {}", f.reason, f.detail.map(|d| d.to_string()).unwrap_or_default())))?;
    }
    if only_look {
        let has = file.metadata().map_or(bytes, |m| m.len());
        return if has == bytes { Ok(format!("{size} for volumes in {}", file.display())) } else { Err(not(&format!("it is there already, with {has} bytes and not {bytes}"))) };
    }
    ng_volume::reserve(&state, bytes).map_err(|e| not(&e))?;
    let device = ng_volume::attach(&state)?.ok_or_else(|| not(&"it is gone"))?;
    // The file is new, or was made by a run of this that was cut off: it is read as any disk is.
    ng_volume::make_group(&name, &device, whole, &state)
}

fn bytes(size: &str) -> Option<u64> {
    // As a declaration has them, or with the `B`.
    let units = [("Mi", 20), ("Gi", 30), ("Ti", 40)];
    let size = size.strip_suffix('B').unwrap_or(size);
    let (number, shift) = units.iter().find_map(|(unit, shift)| Some((size.strip_suffix(unit)?, shift)))?;
    number.trim().parse::<u64>().ok()?.checked_mul(1 << shift)
}

/// Ends what this node runs. While an agent has the state's lock it is refused, and changes nothing.
fn drain(args: impl Iterator<Item = OsString>) -> Result<(), String> {
    let [state, run, programs, kept] = parse(["--state", "--run", "--programs", "--group"], args)?;
    let dirs = runtimes::dirs(need(state, "--state")?, need(run, "--run")?, &need(programs, "--programs")?)?;
    let path = dirs.state.join("lock");
    let lock = File::open(&path).map_err(|e| format!("{}: {e}: no agent has run here", path.display()))?;
    // It reads the node's key, as the agent does.
    closed()?;
    let began = Instant::now();
    while let Err(e) = flock(&lock, FlockOperation::NonBlockingLockExclusive) {
        let who = open_in(&path);
        // A tool of an agent that has gone may have it still, and has a minute, as in `only_one`.
        if e != Errno::WOULDBLOCK || (who.contains("ng-agent") && began.elapsed() > SAID_AFTER) {
            return Err(format!("nothing is ended: {}: {e}: it is open in {who}. An agent that runs would start again what is ended", path.display()));
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    drain::drain(&dirs, kept.map(group).transpose()?, &lock)
}

/// No core file, and no other process reads its memory.
fn closed() -> Result<(), String> {
    set_dumpable_behavior(DumpableBehavior::NotDumpable).map_err(|e| format!("closing its memory to others: {e}"))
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

/// What the machine runs already, by instance, and which execution has which volume.
fn found(node: &Node) -> Result<(BTreeMap<Id, Here>, Holds), String> {
    let mut by_instance: BTreeMap<Id, Here> = BTreeMap::new();
    let Machine { executions, unread, aside, strange } = ng_sandbox::found(&node.dirs).map_err(|e| format!("{e:?}"))?;
    let holds = volumes::holds(&executions, &aside);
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
        node.hold_range(id, of.as_ref().map(|w| w.range));
        // One that may be any instance's has a worker of its own, which removes it.
        let (instance, generation) = of.map_or((id.0, 0), |w| (w.instance, w.generation));
        by_instance.entry(instance).or_default().aside.push((id, generation, why));
    }
    Ok((by_instance, holds))
}

fn run() -> Result<ExitCode, String> {
    if std::env::args_os().nth(1).is_some_and(|a| a == confined::WORD) {
        let Err(why) = confined::enter(std::env::args_os().skip(2));
        return Err(why);
    }
    let mut args = std::env::args_os().skip(1).peekable();
    if args.next_if(|a| a == MAKE_GROUP).is_some() {
        println!("ng-agent: {}", make_group(args.collect())?);
        return Ok(ExitCode::SUCCESS);
    }
    if args.next_if(|a| a == DRAIN).is_some() {
        return drain(args).map(|()| ExitCode::SUCCESS);
    }
    if args.next_if(|a| a == FREEZE).is_some() {
        return backups::freeze(args).map(|()| ExitCode::SUCCESS);
    }
    if args.next_if(|a| a == THAW).is_some() {
        return backups::thaw(args).map(|()| ExitCode::SUCCESS);
    }
    let [state, run, programs, kept, join] = parse(["--state", "--run", "--programs", "--group", "--join"], args)?;
    let dirs = runtimes::dirs(need(state, "--state")?, need(run, "--run")?, &need(programs, "--programs")?)?;
    let (kept, join) = (kept.map(group).transpose()?, join.map(PathBuf::from));
    // It holds secrets and the node's key.
    closed()?;
    let fault = |e| format!("{e:?}");
    ng_sandbox::make_folders(&dirs, facts::memory()?.offered).map_err(fault)?;
    let only = only_one(&dirs.state)?;
    let Some(identity) = Identity::open(&dirs.state, join.as_deref())? else {
        eprintln!("ng-agent: this machine's node was removed, and nothing runs here. It is a node again by a new join file");
        return Ok(ExitCode::from(OUT));
    };
    println!("ng-agent: node {} of {}", identity.node(), identity.server());
    let boot = std::fs::read_to_string("/proc/sys/kernel/random/boot_id").map_err(|e| format!("the machine's boot: {e}"))?;
    let boot: Id = serde_json::from_value(boot.trim().replace('-', "").into()).map_err(|e| format!("the machine's boot: {e}"))?;

    let (waker, edge_waker, relay_waker, names_waker) = (Waker::new()?, Waker::new()?, Waker::new()?, Waker::new()?);
    let node = Arc::new(Node::new(dirs, only, identity.network(), waker.clone(), edge_waker.clone(), relay_waker.clone(), names_waker.clone()));
    let (found, holds) = found(&node)?;
    runtimes::sweep(&node.dirs);
    let volumes = Arc::new(Volumes::new(Arc::clone(&node), kept, holds)?);
    let stores = Arc::new(Stores {
        images: Arc::new(Images::new(&node.dirs).map_err(|e| format!("the images: {e}"))?),
        bulk: Bulk::new(&node.dirs)?,
        secrets: Secrets::new(&node.dirs).map_err(|e| format!("the secrets: {e}"))?,
        // Before the volumes' thread: what a run left that was cut off goes first.
        backups: Backups::new(&node, &volumes)?,
        volumes,
    });
    stores.volumes.start()?;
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
    let relay = Relayer::start(Arc::clone(&node), relay_waker)?;
    let edge = Edge::start(Arc::clone(&node), edge_waker, relay)?;
    let resolver = Resolver::start(Arc::clone(&node), names_waker)?;
    let renewal = Renewal::new(node.dirs.runtime.clone());
    let refusal = link::Link::new(identity, node, stores, edge, resolver, waker, identity::fresh()?, boot, workers, renewal).run()?;
    eprintln!("ng-agent: this machine is no node any more: {refusal:?}; nothing runs here");
    Ok(ExitCode::from(OUT))
}

fn main() -> ExitCode {
    run().unwrap_or_else(|e| {
        eprintln!("ng-agent: {e}");
        ExitCode::FAILURE
    })
}
