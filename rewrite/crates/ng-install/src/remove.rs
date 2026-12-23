//! Takes from a machine what an install or a join put there. What runs ends first, each instance
//! within its time to stop. With the cluster's name typed back, all it holds goes too, its volumes
//! after everything else that holds data.

use crate::bundle::{AGENT, DRAIN, OURS, SERVER};
use crate::files::{self, CLUSTER, COMMAND, ETC, IDENTITY, NODE, PROGRAMS, RUN, SLICE, STATE, UNITS, USER, VOLUMES, run, setting};
use crate::{CREDENTIAL, Missing, Remove, Said, Stopped, machine, step};
use std::fs;
use std::io::ErrorKind;
use std::path::Path;

pub fn remove(ask: &Remove, say: &mut dyn FnMut(Said)) -> Result<(), Stopped> {
    let groups = check(ask).map_err(Stopped::Missing)?;
    let agent = Path::new(PROGRAMS).join("ng-agent");
    step(say, "what runs here", || {
        stop(AGENT)?;
        let mut ran = "no instance ran";
        if agent.exists() && Path::new(IDENTITY).exists() {
            let group = machine::group().map(|g| ["--group".to_owned(), g]).into_iter().flatten().collect::<Vec<_>>();
            let words = ["drain", "--state", NODE, "--run", RUN, "--programs", PROGRAMS].into_iter().chain(group.iter().map(String::as_str)).collect::<Vec<_>>();
            run(&agent.display().to_string(), &words)?;
            ran = "every instance has ended";
        }
        stop(DRAIN)?;
        stop(SERVER)?;
        Ok(ran.to_owned())
    })?;
    step(say, "what the kernel has of it", || {
        unmount()?;
        let _ = fs::remove_dir(SLICE);
        if let Some(group) = groups.first() {
            run("vgchange", &["-q", "-an", group])?;
        }
        detach()?;
        delete(&[RUN])?;
        Ok("no mount, no device".to_owned())
    })?;
    step(say, "the units and the programs", || {
        for unit in [AGENT, DRAIN, SERVER] {
            delete(&[&format!("{UNITS}/{unit}")])?;
        }
        run("systemctl", &["daemon-reload"])?;
        for program in OURS {
            delete(&[&format!("{PROGRAMS}/{program}")])?;
        }
        let left = [folder_goes("/usr/local/lib/nextgen/gvisor-bin")?, folder_goes(PROGRAMS)?].concat();
        if ask.purge.is_none() {
            delete(&[COMMAND])?;
        }
        Ok(format!("gone{left}"))
    })?;
    if ask.purge.is_none() {
        say(Said::Done(format!("{ETC}, {STATE} and the volumes stay: an install with the same name goes on from them")));
        return Ok(());
    }
    step(say, "the store and the keys", || {
        delete(&[files::STORE, files::VALUES, files::ROOT_KEY, files::TOKENS, CREDENTIAL, files::JOIN, files::FIRST])?;
        Ok("gone".to_owned())
    })?;
    step(say, "the volumes", || volumes(&groups))?;
    step(say, "the rest", || {
        delete(&[NODE])?;
        let mut left = folder_goes(STATE)?;
        if files::user().is_some() {
            run("userdel", &[USER])?;
        }
        // It goes with the user, unless that was cut off.
        if files::has_group() {
            run("groupdel", &[USER])?;
        }
        // The last of it says whose it was, for a run that goes on from here.
        delete(&[files::AGENT, CLUSTER])?;
        left += &folder_goes(ETC)?;
        delete(&[COMMAND])?;
        Ok(format!("gone{left}"))
    })
}

/// Before anything is stopped. Gives the volume group, if this node has one.
fn check(ask: &Remove) -> Result<Vec<String>, Vec<Missing>> {
    let mut missing = Vec::new();
    let mut no = |what: String, fix: &str| missing.push(Missing { what, fix: fix.to_owned() });
    if !rustix::process::geteuid().is_root() {
        no("this was not started by root".to_owned(), "run it again with sudo");
    }
    let joined = machine::joined();
    let name = setting(CLUSTER, "NEXTGEN_CLUSTER");
    if let Some(typed) = &ask.purge {
        let mut other = |what: &str, name: &str| {
            if name != typed {
                no(format!("{typed:?} is not the name of this {what}, and all that it holds would be deleted"), &format!("give its name, {name}, if that is meant"));
            }
        };
        // A purge that was cut off deleted these before the name.
        let left = [files::STORE, files::VALUES, files::ROOT_KEY].into_iter().find(|p| !machine::is_empty(p));
        match (name, joined.as_ref(), left) {
            (None, _, Some(left)) => {
                no(format!("{left} is there, and {CLUSTER}, which says whose it is, is gone"), &format!("put {CLUSTER} back, or delete {left} yourself"));
            }
            (Some(name), ..) => other("cluster", &name),
            (None, Some(j), None) => other("node", &j.node),
            // The step that removes the volumes removes their file, and the identity goes after it.
            (None, None, None) => {
                if let Some(left) = [IDENTITY, VOLUMES].into_iter().find(|p| Path::new(p).exists()) {
                    no(format!("{left} is there, and whose node this is cannot be read from {IDENTITY}"), &format!("put {IDENTITY} back, or delete {left} yourself"));
                }
            }
        }
    }
    let mut groups = Vec::new();
    if let Some(group) = machine::group() {
        match run("vgs", &["--noheadings", "-o", "vg_tags", "-S", &format!("vg_name={group}")]) {
            Err(why) => no(why, "without lvm2 the volumes cannot be taken off"),
            // It is gone, as after a run that was cut off.
            Ok(tags) if tags.is_empty() => {}
            Ok(_) if ask.purge.is_none() => groups.push(group),
            Ok(_) => {
                let ours = joined.and_then(|j| j.network).map(|n| format!("nextgen.cluster={n}"));
                match run("lvs", &["--noheadings", "--separator", " ", "-o", "lv_name,lv_tags", &group]) {
                    // What cannot be seen is not deleted.
                    Err(why) => no(why, "see why with `lvs`, and try again"),
                    Ok(all) => {
                        for line in all.lines().map(str::trim) {
                            let (name, tags) = line.split_once(' ').unwrap_or((line, ""));
                            if !name.starts_with("ngv-") || !tags.split(',').any(|t| Some(t) == ours.as_deref()) {
                                no(format!("{group}/{name} is no volume of this cluster"), &format!("move it away, or `lvremove {group}/{name}` if nobody needs it"));
                            }
                        }
                    }
                }
                groups.push(group);
            }
        }
    }
    if missing.is_empty() { Ok(groups) } else { Err(missing) }
}

fn stop(unit: &str) -> Result<(), String> {
    if !Path::new(UNITS).join(unit).exists() {
        return Ok(());
    }
    run("systemctl", &["disable", "--now", unit])?;
    // One that failed would be listed for as long as the machine runs.
    let _ = run("systemctl", &["reset-failed", unit]);
    Ok(())
}

/// Whatever is mounted below our folders, the last first.
fn unmount() -> Result<(), String> {
    let mounts = fs::read_to_string("/proc/self/mountinfo").map_err(|e| format!("the mounts: {e}"))?;
    let ours = |at: &&str| [RUN, NODE].iter().any(|f| at.strip_prefix(f).is_some_and(|below| below.starts_with('/')));
    mounts.lines().filter_map(|l| l.split(' ').nth(4)).filter(ours).collect::<Vec<_>>().into_iter().rev().try_for_each(|at| run("umount", &[at]).map(drop))
}

/// The devices of files below our folder: that of the volumes, and an execution's own disk.
fn detach() -> Result<(), String> {
    for line in run("losetup", &["--noheadings", "--list", "--output", "NAME,BACK-FILE"])?.lines() {
        if let Some((device, file)) = line.split_once(' ')
            && file.trim().starts_with(&format!("{NODE}/"))
        {
            run("losetup", &["-d", device])?;
        }
    }
    Ok(())
}

/// Deletes these, which may not be there, and never what is mounted below them. `rm` goes down a tree
/// of any depth, which a program in one could have made.
fn delete(paths: &[&str]) -> Result<(), String> {
    run("rm", &[&["-rf", "--one-file-system", "--"], paths].concat()).map(drop)
}

/// Removes a folder of ours that is empty. What a person put there stays, and is told.
fn folder_goes(path: &str) -> Result<String, String> {
    match fs::remove_dir(path) {
        Ok(()) => Ok(String::new()),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(String::new()),
        Err(e) if e.kind() == ErrorKind::DirectoryNotEmpty => Ok(format!("; {path} holds what no install put there, and stays")),
        Err(e) => Err(format!("{path}: {e}")),
    }
}

/// Every volume, its group, and what LVM keeps of it. `check` saw that all in it is this cluster's.
fn volumes(groups: &[String]) -> Result<String, String> {
    let mut said = "gone".to_owned();
    for group in groups {
        // The file of the node's own is a disk again for as long as this takes.
        let device = if Path::new(VOLUMES).exists() { Some(run("losetup", &["--find", "--show", VOLUMES])?) } else { None };
        let disks = run("pvs", &["--noheadings", "-o", "pv_name", "-S", &format!("vg_name={group}")])?;
        run("vgremove", &["-q", "--force", "--yes", group])?;
        for disk in disks.lines().map(str::trim) {
            run("pvremove", &["-q", "--yes", disk])?;
            if device.is_none() && run("blkdiscard", &["--force", disk]).is_err() {
                said += &format!("; {disk} cannot forget by itself what volumes had written there: `blkdiscard --zeroout {disk}` writes zeros over all of it");
            }
        }
        detach()?;
    }
    // Also of a group whose file is not attached, as after a `remove` before this one.
    if let Some(group) = machine::group() {
        forget(&group)?;
    }
    delete(&[VOLUMES])?;
    Ok(said)
}

/// What LVM and udev keep of a group that is gone.
fn forget(group: &str) -> Result<(), String> {
    for kept in fs::read_dir("/etc/lvm/archive").into_iter().flatten().flatten().map(|f| f.path()) {
        if kept.file_name().is_some_and(|n| n.to_string_lossy().starts_with(&format!("{group}_"))) {
            delete(&[&kept.display().to_string()])?;
        }
    }
    delete(&[&format!("/etc/lvm/backup/{group}")])?;
    // udev has the group's volumes made active when it sees it. One of these that failed would stay.
    let unit = format!("lvm-activate-{group}.service");
    let _ = run("udevadm", &["settle"]);
    let _ = run("systemctl", &["stop", &unit]);
    let _ = run("systemctl", &["reset-failed", &unit]);
    Ok(())
}
