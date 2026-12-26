//! `ng-agent drain` (ADR 0014): ends what this node runs, each within its own time to stop, and gives
//! back what the agent made in the kernel. A unit of its own runs it when the machine shuts down, and
//! `nextgen` before it takes the node off a machine.
//!
//! It is refused while an agent has the state's lock, since that one would start again what is ended.
//! Nothing of the state changes but how each execution ended: the next agent tells that, and starts
//! again what its set asks for. What this ended is told as lost with its machine, whatever its own
//! status was, since that says nothing against the application. What had ended before keeps its own
//! end.

use crate::identity::{self, Network};
use ng_nodeproto::v1::{Fault, Reason};
use ng_nodenet::NetPlan;
use ng_sandbox::{Dirs, Found, Machine, group};
use ng_volume::Group;
use std::fs::{self, File};
use std::thread::{Builder, scope, sleep};
use std::time::{Duration, Instant};

const LOOK_EACH: Duration = Duration::from_millis(20);

/// One that fails keeps none of the rest from being done. The error is every failure, in words.
pub fn drain(dirs: &Dirs, kept: Option<String>, lock: &File) -> Result<(), String> {
    let mut wrong = Vec::new();
    let mut note = |what: &str, fault: Fault| wrong.push(format!("{what}: {fault:?}"));
    // First of all: a program that waits for a frozen volume ends by no signal.
    if let Err(e) = crate::backups::window(&dirs.run).map_err(|e| Fault::internal(&e)).and_then(|w| w.settle(lock).map(|_| ())) {
        note("a freeze", e);
    }
    match ng_sandbox::found(dirs) {
        Err(e) => note("what runs here", e),
        Ok(Machine { executions, aside, unread: _, strange: _ }) => {
            let ends: Vec<Result<(), Fault>> = scope(|s| {
                let ends: Vec<_> = executions.iter().map(|f| Builder::new().spawn_scoped(s, move || end(f, dirs))).collect();
                let internal = |e: String| Err(Fault::internal(&e));
                ends.into_iter().map(|t| t.map_or_else(|e| internal(e.to_string()), |t| t.join().unwrap_or_else(|_| internal("a thread failed".into())))).collect()
            });
            ends.into_iter().filter_map(Result::err).for_each(|e| note("ending an instance", e));
            for a in aside {
                ng_sandbox::discard(a.id, dirs).unwrap_or_else(|e| note("one set aside", e));
            }
        }
    }
    // The gateway, the resolver and the fetchers, and whatever of the above did not end.
    for g in fs::read_dir(group::path("")).into_iter().flatten().flatten().filter(|g| g.path().is_dir()) {
        group::end(&g.file_name().to_string_lossy()).unwrap_or_else(|e| note("a cgroup", Fault::internal(&e.to_string())));
    }
    match identity::network(&dirs.state) {
        Err(e) => note("whose node this is", Fault::internal(&e)),
        // It never had a network, nor a volume.
        Ok(None) => {}
        Ok(Some(Network { address, prefix })) => {
            let nothing = NetPlan { address, prefix, executions: vec![], calls: vec![], outside: vec![], opened: vec![], resolves: false, programs: None };
            if let Err(e) = ng_nodenet::apply(&nothing, &dirs.run.join("net"), lock) {
                note("the network", e);
            }
            if let Some(name) = kept {
                let volumes = Group { name, cluster: prefix, mounts: dirs.run.join("volumes") };
                // Those of a run of backups go. When the machine shuts down systemd starts no timer any more,
                // so they stay then, and the next agent removes them.
                volumes.close_snapshots().unwrap_or_else(|e| note("a snapshot", Fault::internal(&e.to_string())));
                if let Err(e) = crate::backups::window(&dirs.run).map_err(|e| Fault::internal(&e)).and_then(|w| volumes.sweep(None, &w, lock)) {
                    eprintln!("ng-agent: the snapshots of a run of backups stay: {e:?}");
                }
                for id in volumes.mounted() {
                    volumes.unmount(id, lock).unwrap_or_else(|e| note("a volume", e));
                }
            }
        }
    }
    if wrong.is_empty() { Ok(()) } else { Err(wrong.join("\n")) }
}

/// Asks it to end, by the signal of its image; ends it once its time is over; and takes its end.
fn end(f: &Found, dirs: &Dirs) -> Result<(), Fault> {
    let until = Instant::now() + Duration::from_millis(f.asked.stop_grace_ms.into());
    let (mut asked, mut noted) = (false, None);
    loop {
        match ng_sandbox::ended(f.id, dirs) {
            Ok(None) => {}
            Ok(Some(end)) => {
                if f.running.is_some() {
                    let id: String = f.asked.id.0.iter().map(|b| format!("{b:02x}")).collect();
                    eprintln!("ng-agent: instance {id}: generation {} ended: {:?}, asked with signal {}", f.asked.generation, end.exit, f.stop_signal);
                }
                return noted.unwrap_or(Ok(()));
            }
            // It never started, and nothing of it is left.
            Err(Fault { reason: Reason::Tool { .. }, .. }) => return ng_sandbox::discard(f.id, dirs),
            Err(e) => return Err(e),
        }
        // With no note it is ended all the same, and its end is told as its own.
        noted.get_or_insert_with(|| ng_sandbox::note_drained(f.id, dirs));
        if until <= Instant::now() {
            ng_sandbox::kill(f.id, dirs)?;
        } else if !asked {
            asked = ng_sandbox::ask(f.id, f.stop_signal, dirs);
        }
        sleep(LOOK_EACH);
    }
}
