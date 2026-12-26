//! Cgroups, all below `nextgen.slice`: two for each execution, and one for each program of ours
//! that holds no privilege. A cgroup has all its limits before anything is in it (rule 6).

use crate::Cpu;
use crate::place::patiently;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::thread::sleep;
use std::time::Duration;

const ALL: &str = "/sys/fs/cgroup";
pub(crate) const SLICE: &str = "nextgen.slice";

/// Where the cgroup of this name is.
pub fn path(name: &str) -> PathBuf {
    Path::new(ALL).join(SLICE).join(name)
}

pub(crate) fn make_slice() -> io::Result<()> {
    let slice = Path::new(ALL).join(SLICE);
    fs::create_dir_all(&slice)?;
    for folder in [Path::new(ALL), &slice] {
        fs::write(folder.join("cgroup.subtree_control"), "+memory +pids +cpu")?;
    }
    Ok(())
}

/// Makes a new cgroup with these limits, and no swap.
pub fn make(name: &str, memory: u64, processes: u32, cpu: Cpu) -> io::Result<()> {
    make_slice()?;
    let at = path(name);
    fs::create_dir(&at)?;
    let set = |file: &str, value: String| fs::write(at.join(file), value);
    set("memory.max", memory.to_string())?;
    set("memory.swap.max", "0".to_owned())?;
    // What is out of memory ends whole, and not one process of it.
    set("memory.oom.group", "1".to_owned())?;
    set("pids.max", processes.to_string())?;
    set("cpu.weight", cpu.weight.to_string())?;
    if let Some(most) = cpu.most {
        const PERIOD: u64 = 100_000;
        set("cpu.max", format!("{} {PERIOD}", u64::from(most.get()) * PERIOD / 1000))?;
    }
    Ok(())
}

/// Whether a process is in it.
pub fn is_populated(name: &str) -> bool {
    fs::read_to_string(path(name).join("cgroup.events")).is_ok_and(|t| t.contains("populated 1"))
}

/// The program that each process in it runs, as far as that can be read.
pub fn programs(name: &str) -> Vec<PathBuf> {
    let all = fs::read_to_string(path(name).join("cgroup.procs")).unwrap_or_default();
    all.lines().filter_map(|pid| fs::read_link(format!("/proc/{pid}/exe")).ok()).collect()
}

/// The kernel ends every process in it, and the wait is for them to have gone.
pub(crate) fn kill(name: &str) {
    let _ = fs::write(path(name).join("cgroup.kill"), "1");
    for _ in 0..200 {
        if !is_populated(name) {
            return;
        }
        sleep(Duration::from_millis(10));
    }
}

/// Ends all that is in it, and removes it. Safe to repeat. What enters it meanwhile is ended too.
pub fn end(name: &str) -> io::Result<()> {
    for _ in 0..2 {
        kill(name);
        if patiently(|| fs::remove_dir(path(name))).is_ok() {
            return Ok(());
        }
    }
    kill(name);
    patiently(|| fs::remove_dir(path(name)))
}
