//! What this machine has and can do, for the hello, and for a report when it has changed.

use crate::node::Stores;
use ng_crypto::Sha256;
use ng_model::Hash;
use ng_nodeproto::v1::{Delivers, Facts, Isolation, Memory, Runtime, Space};
use ng_sandbox::Dirs;
use std::fs::File;
use std::io::Read;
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

/// Whether `runsc` runs here, and which it is. A node's programs stay the same while its agent runs.
fn runtime(dirs: &Dirs) -> Result<&'static (bool, Runtime), String> {
    static ONCE: OnceLock<(bool, Runtime)> = OnceLock::new();
    if let Some(known) = ONCE.get() {
        return Ok(known);
    }
    let runsc = dirs.programs.join("runsc");
    let not = |e| format!("runsc: {e}");
    let id = sum(File::open(&runsc).map_err(not)?).map_err(not)?;
    let said = Command::new(runsc).arg("--version").output().map_err(not)?;
    let version = String::from_utf8_lossy(&said.stdout).lines().next().unwrap_or_default().to_owned();
    Ok(ONCE.get_or_init(|| (said.status.success(), Runtime { id, version })))
}

/// The SHA-256 of a file, a part of it in memory at a time.
fn sum(mut file: File) -> std::io::Result<Hash> {
    let (mut sum, mut part) = (Sha256::default(), vec![0; 64 << 10]);
    loop {
        match file.read(&mut part)? {
            0 => return Ok(Hash(sum.finish())),
            n => sum.update(&part[..n]),
        }
    }
}

/// What of the facts can change while the agent runs, and is told then. The disk's room changes all
/// the time, and goes along.
pub fn changing(stores: &Stores) -> (Vec<Delivers>, Option<Space>) {
    // Each part of the agent adds what it delivers, once it does.
    let mut delivers = vec![Delivers::Scratch, Delivers::Files, Delivers::Secrets, Delivers::Calls, Delivers::Outside, Delivers::Ipv4Relay, Delivers::SignIn];
    // Also while its group is not here: nothing that rests on a volume here is called back for that.
    if stores.volumes.kept() {
        delivers.push(Delivers::Volumes);
    }
    if stores.backups.kept() {
        delivers.push(Delivers::Backups);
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
        // Nothing on the machine says it yet.
        bundle: 0,
        runtime: runtime.clone(),
        cpus: std::thread::available_parallelism().ok().and_then(|n| u32::try_from(n.get()).ok()).and_then(NonZeroU32::new).unwrap_or(NonZeroU32::MIN),
        memory: memory()?,
        group,
        disk: Space { used: (disk.f_blocks - disk.f_bfree) * disk.f_frsize, free: disk.f_bavail * disk.f_frsize },
    })
}
