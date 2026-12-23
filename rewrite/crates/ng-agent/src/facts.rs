//! What this machine has and can do, for the hello, and for a report when it has changed.

use crate::node::Stores;
use ng_nodeproto::v1::{Delivers, Facts, Isolation, Memory, Space};
use ng_sandbox::Dirs;
use std::num::NonZeroU32;
use std::process::Command;
use std::sync::OnceLock;

/// What a node keeps of its memory: 512 MiB for the system, and a share for the platform's own
/// programs.
const KEPT: u64 = (512 + 128) << 20;

/// What this machine's memory comes to for instances, and for the node itself.
pub fn memory() -> Result<Memory, String> {
    let total = std::fs::read_to_string("/proc/meminfo")
        .ok()
        .and_then(|t| t.lines().find_map(|l| l.strip_prefix("MemTotal:")?.trim().strip_suffix("kB")?.trim().parse::<u64>().ok()))
        .ok_or("/proc/meminfo has no total")?
        << 10;
    let kept = KEPT.min(total);
    Ok(Memory { offered: total - kept, kept })
}

/// Whether `runsc` runs here, and its version. A node's programs stay the same while its agent runs.
fn runtime(dirs: &Dirs) -> Result<&'static (bool, String), String> {
    static ONCE: OnceLock<(bool, String)> = OnceLock::new();
    if let Some(known) = ONCE.get() {
        return Ok(known);
    }
    let version = Command::new(dirs.programs.join("runsc")).arg("--version").output().map_err(|e| format!("runsc: {e}"))?;
    let first = String::from_utf8_lossy(&version.stdout).lines().next().unwrap_or_default().to_owned();
    Ok(ONCE.get_or_init(|| (version.status.success(), first)))
}

/// What of the facts can change while the agent runs, and is told then. The disk's room changes all
/// the time, and goes along.
pub fn changing(stores: &Stores) -> (Vec<Delivers>, Option<Space>) {
    // Each part of the agent adds what it delivers, once it does. Declared files are fetched and
    // checked here (`bulk`), and wait for a control plane that answers `BulkAsk::File`.
    let mut delivers = vec![Delivers::Scratch, Delivers::Secrets, Delivers::Calls, Delivers::Outside, Delivers::Ipv4Relay];
    // Also while its group is not here: nothing that rests on a volume here is called back for that.
    if stores.volumes.kept() {
        delivers.push(Delivers::Volumes);
    }
    (delivers, stores.volumes.space())
}

pub fn now(dirs: &Dirs, (delivers, group): (Vec<Delivers>, Option<Space>)) -> Result<Facts, String> {
    let arch = crate::images::arch().ok_or("no release is made for this processor")?;
    let (runs, runtime) = runtime(dirs)?;
    let disk = rustix::fs::statvfs(&dirs.state).map_err(|e| format!("{}: {e}", dirs.state.display()))?;
    Ok(Facts {
        arch,
        kernel: rustix::system::uname().release().to_string_lossy().into_owned(),
        classes: if *runs { vec![Isolation::Sandbox] } else { Vec::new() },
        delivers,
        runtime: runtime.clone(),
        cpus: std::thread::available_parallelism().ok().and_then(|n| u32::try_from(n.get()).ok()).and_then(NonZeroU32::new).unwrap_or(NonZeroU32::MIN),
        memory: memory()?,
        group,
        disk: Space { used: (disk.f_blocks - disk.f_bfree) * disk.f_frsize, free: disk.f_bavail * disk.f_frsize },
    })
}
