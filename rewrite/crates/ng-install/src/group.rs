//! The volume group that this node was given, when its cluster is taken off the machine: whose it is,
//! what is in it, and its end. A volume that was not seen is never removed, a group that is not here is
//! never called gone, and a disk is cleared only where it is surely the one that the group was on.

use crate::files::{CLEARING, NODE, VOLUMES, named, put, run};
use serde_json::{Value as Json, json};
use std::fs::{self, File};
use std::io::{ErrorKind, Seek, SeekFrom};
use std::path::Path;

/// The tag of a group that this platform was given, and how its volumes' names begin (ng-volume).
const TAG: &str = "nextgen.group";
const VOLUME: &str = "ngv-";

/// One of the groups of a name.
pub struct Group {
    /// It has this platform's tag.
    pub ours: bool,
    /// All its disks are here.
    pub whole: bool,
}

/// Every group of this name that LVM sees now.
pub fn look(name: &str) -> Result<Vec<Group>, String> {
    let all = run("vgs", &["--noheadings", "--separator", " ", "-o", "vg_missing_pv_count,vg_tags", "-S", &format!("vg_name={name}")])?;
    let one = |line: &str| {
        let (missing, tags) = line.split_once(' ').unwrap_or((line, ""));
        Group { ours: tags.split(',').any(|t| t == TAG), whole: missing == "0" }
    };
    Ok(all.lines().map(|l| one(l.trim())).collect())
}

/// What a group has: the volumes of this cluster, and all else, by name. LVM's own hidden parts too.
pub struct Has {
    pub ours: Vec<String>,
    pub others: Vec<String>,
}

/// `cluster`: the tag that this cluster's volumes have.
pub fn has(group: &str, cluster: Option<&str>) -> Result<Has, String> {
    let all = run("lvs", &["-a", "--noheadings", "--separator", " ", "-o", "lv_name,lv_tags", group])?;
    let mut has = Has { ours: Vec::new(), others: Vec::new() };
    for line in all.lines().map(str::trim) {
        let (name, tags) = line.split_once(' ').unwrap_or((line, ""));
        let ours = name.starts_with(VOLUME) && cluster.is_some_and(|c| tags.split(',').any(|t| t == c));
        if ours { &mut has.ours } else { &mut has.others }.push(format!("{group}/{}", name.trim_matches(['[', ']'])));
    }
    Ok(has)
}

/// Has the volumes' file be a disk, as it is while an agent runs. True: it was none before.
pub fn attach() -> Result<bool, String> {
    if !Path::new(VOLUMES).exists() || own_disk()?.is_some() {
        return Ok(false);
    }
    run("losetup", &["--find", "--show", VOLUMES]).map(|_| true)
}

/// The device of the volumes' file, if it is a disk now.
fn own_disk() -> Result<Option<String>, String> {
    let device = run("losetup", &["--noheadings", "--output", "NAME", "--associated", VOLUMES])?;
    Ok(Some(device).filter(|d| !d.is_empty()))
}

/// Has the kernel know nothing of the group any more. It stays as it is, on its disks.
pub fn off(group: &str) -> Result<(), String> {
    calm(group);
    run("vgchange", &["-q", "-an", group]).map(drop)
}

/// udev has a group's volumes made active when it sees its disks, in a unit of its own, which could act
/// after us. One of these that failed would stay.
fn calm(group: &str) {
    let unit = format!("lvm-activate-{group}.service");
    let _ = run("udevadm", &["settle"]);
    let _ = run("systemctl", &["stop", &unit]);
    let _ = run("systemctl", &["reset-failed", &unit]);
}

/// Lets go of the devices of files below our folder: that of the volumes, and an execution's own disk.
/// The answer names those that are not as they were.
pub fn detach() -> Result<String, String> {
    let mut said = String::new();
    for line in run("losetup", &["--noheadings", "--list", "--output", "NAME,BACK-FILE"])?.lines() {
        if let Some((device, file)) = line.split_once(' ')
            && file.trim().starts_with(&format!("{NODE}/"))
        {
            run("losetup", &["-d", device])?;
            if discards_no_more(device) {
                said += &format!("; {device} can give no block back to a disk, whatever file it is of next, until the device is removed or this machine starts again");
            }
        }
    }
    Ok(said)
}

/// The agent has the device of the volumes discard nothing. A kernel of 7.0 keeps that for the device
/// after its file is gone, with a block of no size, and then takes no other word for it.
fn discards_no_more(device: &str) -> bool {
    let queue = Path::new("/sys/class/block").join(device.trim_start_matches("/dev/")).join("queue");
    let is_zero = |name: &str| fs::read_to_string(queue.join(name)).is_ok_and(|v| v.trim() == "0");
    is_zero("discard_granularity") && !is_zero("discard_max_hw_bytes")
}

/// Removes this cluster's volumes and the group. Whatever came into it since the machine was looked at
/// stops this before anything is removed; and what comes in later stops LVM, which removes volumes only
/// by their names here, and no group that has any.
pub fn remove(group: &str, cluster: Option<&str>) -> Result<(), String> {
    let Has { ours, others } = has(group, cluster)?;
    if !others.is_empty() {
        return Err(format!("{} came into the group since this began, and is no volume of this cluster: the group stays as it is. Move that away, or `lvremove {}` if nobody needs it", others.join(", "), others.join(" ")));
    }
    let own = own_disk()?;
    let disks = run("pvs", &["--noheadings", "-o", "pv_name", "-S", &format!("vg_name={group}")])?;
    // Of the volumes' own file nothing is to be cleared: it is deleted.
    note(disks.lines().map(str::trim).filter(|d| own.as_deref() != Some(*d)))?;
    if !ours.is_empty() {
        run("lvremove", &[&["-q", "--yes"], ours.iter().map(String::as_str).collect::<Vec<_>>().as_slice()].concat())?;
    }
    // It asks before it removes a group with something in it. This answers no.
    run("vgremove", &["-qq", group]).map(drop)
}

/// What LVM and udev keep of a group that is gone.
pub fn forget(group: &str) -> Result<(), String> {
    let archive = fs::read_dir("/etc/lvm/archive").into_iter().flatten().flatten();
    let of_it = archive.filter(|f| f.file_name().to_string_lossy().starts_with(&format!("{group}_"))).map(|f| f.path());
    for kept in of_it.chain([Path::new("/etc/lvm/backup").join(group)]) {
        match fs::remove_file(&kept) {
            Err(e) if e.kind() != ErrorKind::NotFound => return Err(named(&kept)(e)),
            Ok(()) | Err(_) => {}
        }
    }
    calm(group);
    Ok(())
}

// ---- The disks that the group was on. They are written down before the group goes, so that a run which
// is cut off after that leaves the next one what to clear. ----

/// Whether a group was removed here, whose disks may not all be cleared.
pub fn is_clearing() -> bool {
    Path::new(CLEARING).exists()
}

/// This start of the machine: until the next, a device is called what it is.
fn boot() -> Result<String, String> {
    let path = Path::new("/proc/sys/kernel/random/boot_id");
    Ok(fs::read_to_string(path).map_err(named(path))?.trim().to_owned())
}

fn size(disk: &str) -> std::io::Result<u64> {
    File::open(disk)?.seek(SeekFrom::End(0))
}

/// A name that the disk itself brings, which is its own after a restart too. None: it has none.
fn lasting(disk: &str) -> Option<String> {
    let real = fs::canonicalize(disk).ok()?;
    // These say what is on a disk, or what somebody called it.
    let of_the_content = |name: &str| ["lvm-pv-uuid-", "dm-name-", "md-name-"].iter().any(|p| name.starts_with(p));
    let links = fs::read_dir("/dev/disk/by-id").ok()?.flatten();
    let its = links.filter(|l| !of_the_content(&l.file_name().to_string_lossy()) && fs::canonicalize(l.path()).is_ok_and(|to| to == real));
    its.filter_map(|l| l.path().to_str().map(str::to_owned)).min()
}

fn note<'a>(disks: impl Iterator<Item = &'a str>) -> Result<(), String> {
    let one = |disk: &str| {
        let size = size(disk).map_err(named(Path::new(disk)))?;
        Ok(match lasting(disk) {
            Some(name) => json!({"disk": name, "size": size}),
            None => json!({"disk": disk, "size": size, "boot": boot()?}),
        })
    };
    let all: Vec<Json> = disks.map(one).collect::<Result<_, String>>()?;
    put(CLEARING, Json::from(all).to_string().as_bytes(), 0o600, None)
}

/// Clears each disk that was noted of what volumes had written there. The answer names those that keep
/// it, for whatever reason.
pub fn clear() -> Result<String, String> {
    let noted = fs::read(CLEARING).map_err(named(Path::new(CLEARING)))?;
    let noted: Vec<Json> = serde_json::from_slice(&noted).map_err(|e| format!("{CLEARING}: {e}"))?;
    let mut said = String::new();
    for disk in &noted {
        let name = disk["disk"].as_str().unwrap_or_default();
        let done = still(name, disk).and_then(|()| run("blkdiscard", &[name]).map(drop));
        if let Err(why) = done {
            said += &format!("; {name} keeps what volumes had written there ({why}). `blkdiscard --zeroout DISK` writes zeros over all of a disk");
        }
    }
    Ok(said)
}

/// Whether it is surely the disk that was noted, and nobody has put anything there since. What LVM
/// itself left on it goes.
fn still(name: &str, noted: &Json) -> Result<(), String> {
    if !noted["boot"].is_null() && noted["boot"] != boot()? {
        return Err("the machine was restarted since, and another disk may be called that now".to_owned());
    }
    if size(name).map_err(|e| e.to_string())? != noted["size"] {
        return Err("it has another size than the disk of the volumes had".to_owned());
    }
    let device = fs::canonicalize(name).map_err(|e| e.to_string())?;
    for line in run("pvs", &["--noheadings", "--separator", " ", "-o", "pv_name,vg_name"])?.lines() {
        match line.split_whitespace().collect::<Vec<_>>().as_slice() {
            // LVM may have another name for it.
            [disk, ..] if fs::canonicalize(disk).ok().as_ref() != Some(&device) => {}
            [disk] => drop(run("pvremove", &["-q", "--yes", disk])?),
            [_, group, ..] => return Err(format!("it is a disk of the volume group {group} now")),
            [] => {}
        }
    }
    let holds = run("wipefs", &["--noheadings", "--output", "TYPE", name])?;
    if holds.is_empty() { Ok(()) } else { Err(format!("it holds something else now: {}", holds.replace('\n', ", "))) }
}
