//! What this machine has and can do, for the hello.

use ng_nodeproto::v1::{Delivers, Facts, Isolation, Memory, Space};
use ng_sandbox::Dirs;
use std::num::NonZeroU32;
use std::process::Command;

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

pub fn now(dirs: &Dirs) -> Result<Facts, String> {
    let arch = crate::images::arch().ok_or("no release is made for this processor")?;
    let version = Command::new(dirs.programs.join("runsc")).arg("--version").output().map_err(|e| format!("runsc: {e}"))?;
    let runtime = String::from_utf8_lossy(&version.stdout).lines().next().unwrap_or_default().to_owned();
    let disk = rustix::fs::statvfs(&dirs.state).map_err(|e| format!("{}: {e}", dirs.state.display()))?;
    Ok(Facts {
        arch,
        kernel: rustix::system::uname().release().to_string_lossy().into_owned(),
        classes: if version.status.success() { vec![Isolation::Sandbox] } else { Vec::new() },
        // Each part of the agent adds what it delivers, once it does. Declared files are fetched and
        // checked here (`bulk`), and wait for a control plane that answers `BulkAsk::File`.
        delivers: vec![Delivers::Scratch, Delivers::Secrets, Delivers::Calls, Delivers::Outside, Delivers::Ipv4Relay],
        runtime,
        cpus: std::thread::available_parallelism().ok().and_then(|n| u32::try_from(n.get()).ok()).and_then(NonZeroU32::new).unwrap_or(NonZeroU32::MIN),
        memory: memory()?,
        group: None,
        disk: Space { used: (disk.f_blocks - disk.f_bfree) * disk.f_frsize, free: disk.f_bavail * disk.f_frsize },
    })
}
