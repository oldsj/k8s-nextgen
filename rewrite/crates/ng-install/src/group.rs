//! The volume group that this node was given, when its cluster is taken off the machine: whose it is,
//! what is in it, and its end. A volume that was not seen is never removed, a group that is not here is
//! never called gone, and a disk is cleared only where it is surely the one that the group was on.

use crate::files::{CLEARING, NODE, VOLUMES, named, put, run};
use serde_json::{Value as Json, json};
use std::fs::{self, File};
use std::io::{self, ErrorKind, Seek, SeekFrom};
use std::path::Path;

/// The tag of a group that this platform was given, and how the names begin of its volumes and of the
/// snapshots that a run of backups made of them (ng-volume).
const TAG: &str = "nextgen.group";
const VOLUME: &str = "ngv-";
const SNAPSHOT: &str = "ngsnap-";
/// Where a snapshot is left, LVM starts `dmeventd` to watch it, also to take it away, and that would stay
/// on the machine.
const UNWATCHED: &str = "activation{monitoring=0}";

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

/// What a group has: the volumes of this cluster and their snapshots, and all else, by name. LVM's own
/// hidden parts too.
pub struct Has {
    ours: Vec<String>,
    snapshots: Vec<String>,
    pub others: Vec<String>,
}

/// `cluster`: the tag that this cluster's volumes have.
pub fn has(group: &str, cluster: Option<&str>) -> Result<Has, String> {
    let all = run("lvs", &["-a", "--noheadings", "--separator", " ", "-o", "lv_name,lv_tags", group])?;
    let mut has = Has { ours: Vec::new(), snapshots: Vec::new(), others: Vec::new() };
    for line in all.lines().map(str::trim) {
        let (name, tags) = line.split_once(' ').unwrap_or((line, ""));
        let ours = cluster.is_some_and(|c| tags.split(',').any(|t| t == c));
        let of = match name {
            _ if ours && name.starts_with(VOLUME) => &mut has.ours,
            _ if ours && name.starts_with(SNAPSHOT) => &mut has.snapshots,
            _ => &mut has.others,
        };
        of.push(format!("{group}/{}", name.trim_matches(['[', ']'])));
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
    run("vgchange", &["--config", UNWATCHED, "-q", "-an", group]).map(drop)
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
    let Has { ours, snapshots, others } = has(group, cluster)?;
    if !others.is_empty() {
        return Err(format!("{} came into the group since this began, and is no volume of this cluster: the group stays as it is. Move that away, or `lvremove {}` if nobody needs it", others.join(", "), others.join(" ")));
    }
    let own = own_disk()?;
    let disks = run("pvs", &["--noheadings", "--separator", " ", "-o", "pv_name,pv_uuid", "-S", &format!("vg_name={group}")])?;
    // Of the volumes' own file nothing is to be cleared: it is deleted.
    note(disks.lines().filter_map(|l| l.trim().split_once(' ')).filter(|(disk, _)| own.as_deref() != Some(*disk)))?;
    // A volume takes its snapshots along, so those go first, by their own names.
    for all in [snapshots, ours].iter().filter(|all| !all.is_empty()) {
        run("lvremove", &[&["--config", UNWATCHED, "-q", "--yes"], all.iter().map(String::as_str).collect::<Vec<_>>().as_slice()].concat())?;
    }
    // It asks before it removes a group with something in it. This answers no.
    run("vgremove", &["-qq", group]).map(drop)
}

/// What LVM and udev keep of a group that is gone.
pub fn forget(group: &str) -> Result<(), String> {
    let archive = fs::read_dir("/etc/lvm/archive").into_iter().flatten().flatten();
    let of_it = archive.filter(|f| is_archive(&f.file_name().to_string_lossy(), group)).map(|f| f.path());
    for kept in of_it.chain([Path::new("/etc/lvm/backup").join(group)]) {
        match fs::remove_file(&kept) {
            Err(e) if e.kind() != ErrorKind::NotFound => return Err(named(&kept)(e)),
            Ok(()) | Err(_) => {}
        }
    }
    calm(group);
    Ok(())
}

/// LVM calls them GROUP_NUMBER-NUMBER.vg, and the name of another group may begin as this one does.
fn is_archive(file: &str, group: &str) -> bool {
    let is_number = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit());
    let numbers = file.strip_prefix(group).and_then(|rest| rest.strip_prefix('_')?.strip_suffix(".vg")?.split_once('-'));
    numbers.is_some_and(|(n, m)| is_number(n) && is_number(m))
}

// ---- The disks that the group was on. They are written down before the group goes, each with the UUID
// of its label, so that a run which is cut off after that leaves the next one what to clear. ----

/// Whether a group was removed here, whose disks may not all be cleared.
pub fn is_clearing() -> bool {
    Path::new(CLEARING).exists()
}

/// This start of the machine: until the next, a device is called what it is.
fn boot() -> Result<String, String> {
    let path = Path::new("/proc/sys/kernel/random/boot_id");
    Ok(fs::read_to_string(path).map_err(named(path))?.trim().to_owned())
}

fn size(disk: &mut File) -> io::Result<u64> {
    disk.seek(SeekFrom::End(0))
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

/// Each disk with the UUID of its label.
fn note<'a>(disks: impl Iterator<Item = (&'a str, &'a str)>) -> Result<(), String> {
    let one = |(disk, uuid): (&str, &str)| {
        let size = File::open(disk).and_then(|mut f| size(&mut f)).map_err(named(Path::new(disk)))?;
        Ok(match lasting(disk) {
            Some(name) => json!({"disk": name, "uuid": uuid, "size": size}),
            None => json!({"disk": disk, "uuid": uuid, "size": size, "boot": boot()?}),
        })
    };
    let all: Vec<Json> = disks.map(one).collect::<Result<_, String>>()?;
    to_clear(&all)
}

fn to_clear(disks: &[Json]) -> Result<(), String> {
    put(CLEARING, Json::from(disks).to_string().as_bytes(), 0o600, None)
}

/// Clears each disk that was noted of what volumes had written there. The answer names those that were
/// not cleared, for whatever reason, and the note has them still.
pub fn clear() -> Result<Vec<String>, String> {
    let noted = fs::read(CLEARING).map_err(named(Path::new(CLEARING)))?;
    let mut noted: Vec<Json> = serde_json::from_slice(&noted).map_err(|e| format!("{CLEARING}: {e}"))?;
    let mut kept = Vec::new();
    while let Some(disk) = noted.get(kept.len()) {
        let name = disk["disk"].as_str().unwrap_or_default();
        match clear_one(name, disk) {
            Ok(()) => {
                noted.remove(kept.len());
                to_clear(&noted)?;
            }
            Err(why) => kept.push(format!("{name} was not cleared of what volumes had written there: {why}. If it is the disk that they were on, `blkdiscard --zeroout DISK` writes zeros over all of it")),
        }
    }
    Ok(kept)
}

fn clear_one(name: &str, noted: &Json) -> Result<(), String> {
    if !noted["boot"].is_null() && noted["boot"] != boot()? {
        return Err("the machine was restarted since, and another disk may be called that now".to_owned());
    }
    let device = fs::canonicalize(name).map_err(|e| e.to_string())?;
    let disk = device.to_str().ok_or("its name is no text")?;
    // Held open to the end: no other disk is given its name meanwhile.
    let mut held = File::open(disk).map_err(|e| e.to_string())?;
    if size(&mut held).map_err(|e| e.to_string())? != noted["size"] {
        return Err("it has another size than the disk of the volumes had".to_owned());
    }
    let has_label = still(&device, noted)?;
    // The label is in the first MiB, and goes last: until all else is cleared it says whose the disk is.
    run("blkdiscard", &["--offset", "1MiB", disk])?;
    if has_label {
        run("pvremove", &["-q", "--yes", disk])?;
    }
    // All of it once more: some disks give back only what is larger than that MiB.
    run("blkdiscard", &[disk]).map(drop)
}

/// Whether it is surely the disk that was noted, and nobody has put anything there since. The answer is
/// whether it has its label. One without is known by the name that it brings itself, or not at all.
fn still(device: &Path, noted: &Json) -> Result<bool, String> {
    let mut has_label = false;
    for line in run("pvs", &["--noheadings", "--separator", " ", "-o", "pv_name,pv_uuid,vg_name"])?.lines() {
        match line.split_whitespace().collect::<Vec<_>>().as_slice() {
            // LVM may have another name for it.
            [disk, ..] if fs::canonicalize(disk).ok().as_deref() != Some(device) => {}
            [_, _, group, ..] => return Err(format!("it is a disk of the volume group {group} now")),
            [_, uuid] if noted["uuid"] == *uuid => has_label = true,
            [_, ..] => return Err("it has a label of LVM that was not noted as that of the volumes' disk".to_owned()),
            [] => {}
        }
    }
    let holds = run("wipefs", &["--noheadings", "--output", "TYPE", &device.to_string_lossy()])?;
    let others: Vec<&str> = holds.lines().map(str::trim).filter(|kind| !(has_label && *kind == "LVM2_member")).collect();
    if !others.is_empty() {
        return Err(format!("it holds something else now: {}", others.join(", ")));
    }
    if !has_label && !noted["boot"].is_null() {
        return Err("it has no label of LVM, and no name of its own by which it can be told from another disk".to_owned());
    }
    Ok(has_label)
}
