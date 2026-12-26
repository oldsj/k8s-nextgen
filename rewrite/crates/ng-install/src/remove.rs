//! Takes from a machine what an install or a join put there. What runs ends first, each instance
//! within its time to stop. With the cluster's name typed back, all it holds goes too, its volumes
//! after everything else that holds data.

use crate::bundle::{AGENT, DRAIN, SERVER};
use crate::files::{self, BEFORE, BUNDLES, CLEARING, CLUSTER, COMMAND, ETC, IDENTITY, JUDGED, NODE, OF_NODE, OF_SERVER, PROGRAMS, RAISE, RUN, RUNTIMES, SLICE, STATE, STORE, UNITS, USER, VALUES, VOLUMES, run, setting};
use crate::{CREDENTIAL, Missing, Remove, Said, Stopped, group, machine, raise, step};
use ng_model::raise::Step;
use std::fs::{self, File};
use std::io::ErrorKind;
use std::path::Path;

/// What a purge says of our folders before it deletes them.
const WHOLE: &str = "everything under /run/nextgen, and under node, store, store.secrets, before and judged in /var/lib/nextgen, goes, whoever put it there";

/// The volume group that this node was told of.
enum Volumes {
    /// None, or one that a purge before this one removed, or a file with nothing that LVM knows.
    None,
    /// LVM has it, and it is ours.
    Here { group: String, cluster: Option<String> },
    /// LVM has none of that name, and nothing says that it was removed.
    Away(String),
}

pub fn remove(ask: &Remove, say: &mut dyn FnMut(Said)) -> Result<(), Stopped> {
    let kept = check(ask).map_err(Stopped::Missing)?;
    let agent = Path::new(OF_NODE).join("ng-agent");
    if let Some(name) = &ask.purge {
        say(Said::Begins(format!("the purge of {name}: {WHOLE}")));
    }
    step(say, "what runs here", || {
        stop(AGENT)?;
        let mut ran = "no instance ran";
        if agent.exists() && Path::new(IDENTITY).exists() {
            let group = machine::group().map(|g| ["--group".to_owned(), g]).into_iter().flatten().collect::<Vec<_>>();
            let words = ["drain", "--state", NODE, "--run", RUN, "--programs", OF_NODE].into_iter().chain(group.iter().map(String::as_str)).collect::<Vec<_>>();
            run(&agent.display().to_string(), &words)?;
            ran = "every instance has ended";
        }
        stop(DRAIN)?;
        stop(SERVER)?;
        Ok(ran.to_owned())
    })?;
    step(say, "what the kernel has of it", || {
        for at in mounts()?.iter().rev().filter(|at| is_agents(at)) {
            run("umount", &[at])?;
        }
        let _ = fs::remove_dir(SLICE);
        if let Volumes::Here { group, .. } = &kept {
            group::off(group)?;
        }
        let left = group::detach()?;
        Ok(format!("no mount, no device{left}{}", delete_whole(RUN)?))
    })?;
    step(say, "the units and the programs", || {
        for unit in [AGENT, DRAIN, SERVER] {
            delete(&[&format!("{UNITS}/{unit}")])?;
        }
        run("systemctl", &["daemon-reload"])?;
        // The command is a link into them. If this is cut off, whoever types it again finds the program.
        let own = Path::new(OF_NODE).join("nextgen");
        if own.exists() {
            files::put(COMMAND, &fs::read(&own).map_err(files::named(&own))?, 0o755, None)?;
        }
        let mut left = String::new();
        for whole in [BUNDLES, RUNTIMES, BEFORE, JUDGED] {
            left += &delete_whole(whole)?;
        }
        delete(&[RAISE, OF_SERVER, OF_NODE])?;
        left += &folder_goes(PROGRAMS)?;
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
        let left = [delete_whole(STORE)?, delete_whole(VALUES)?].concat();
        // The last is what `ngd token` leaves when it is cut off.
        delete(&[files::ROOT_KEY, files::TOKENS, CREDENTIAL, files::JOIN, files::FIRST, "/etc/nextgen/tokens.tmp"])?;
        Ok(format!("gone{left}"))
    })?;
    let mut stays = Vec::new();
    step(say, "the volumes", || volumes(&kept, &mut stays))?;
    step(say, "the rest", || {
        let mut left = delete_whole(NODE)?;
        left += &folder_goes(STATE)?;
        // An install writes this before it makes the account. Without it the account is somebody else's.
        let ours = setting(CLUSTER, "NEXTGEN_CLUSTER").is_some();
        if ours && files::user().is_some() {
            run("userdel", &[USER])?;
        }
        // It goes with the user, unless that was cut off.
        if ours && files::has_group() {
            run("groupdel", &[USER])?;
        }
        if files::user().is_some() || files::has_group() {
            left += &format!("; the account {USER} stays: nothing here says that an install made it");
        }
        // The last of it says which disk keeps data and whose all this was, for a run that goes on from here.
        delete(&[CLEARING, files::AGENT, CLUSTER])?;
        delete(&[COMMAND])?;
        left += &folder_goes(ETC)?;
        Ok(format!("gone{left}"))
    })?;
    if stays.is_empty() {
        return Ok(());
    }
    Err(Stopped::Failed { step: "the volumes".to_owned(), why: format!("all else is gone; {}", stays.join("; ")), again: false })
}

/// Before anything is stopped. Gives the volume group, if this node has one.
fn check(ask: &Remove) -> Result<Volumes, Vec<Missing>> {
    let mut missing = Vec::new();
    let mut no = |what: String, fix: &str| missing.push(Missing { what, fix: fix.to_owned() });
    if !rustix::process::geteuid().is_root() {
        no("this was not started by root".to_owned(), "run it again with sudo");
    }
    if File::open(PROGRAMS).is_ok_and(|f| f.try_lock().is_err()) {
        no("a raise of this machine runs now".to_owned(), "wait for its end");
    }
    match raise::open() {
        // In these two the store may be neither the one from before nor one that has taken anything.
        Ok(Some(r)) if ask.purge.is_none() && matches!(r.step, Step::Started | Step::Back) => {
            no(format!("the raise to bundle {} was cut off where the store is not whole", r.to), "`nextgen raise --go-on` ends it, or `nextgen raise --back` leads back; then this");
        }
        Err(why) if ask.purge.is_none() => no(why, "see why, and try again"),
        Ok(_) | Err(_) => {}
    }
    let joined = machine::joined();
    let name = setting(CLUSTER, "NEXTGEN_CLUSTER");
    if let Some(typed) = &ask.purge {
        let mut other = |what: &str, name: &str| {
            if name != typed {
                no(format!("{typed:?} is not the name of this {what}, and all that it holds would be deleted: {WHOLE}"), &format!("give its name, {name}, if that is meant"));
            }
        };
        // A purge that was cut off deleted these before the name.
        let left = [STORE, VALUES, files::ROOT_KEY].into_iter().find(|p| !machine::is_empty(p));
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
                } else if setting(files::AGENT, "NEXTGEN_VOLUMES").is_none() && !(Path::new(ETC).is_dir() && machine::is_empty(ETC)) {
                    // An install and a join put that file there early, and a purge deletes it late, before its folder.
                    no("nothing on this machine says that it has a cluster or is a node".to_owned(), &format!("give this on the machine of {typed}. Programs alone, which an install that was cut off can leave, go with `nextgen remove`"));
                }
            }
        }
    }
    // What is deleted whole may have a disk of somebody below it.
    let whole = if ask.purge.is_some() { [RUN, STATE].as_slice() } else { &[RUN] };
    match mounts() {
        Err(why) => no(why, "see why, and try again"),
        Ok(all) => {
            let below = |at: &&String| whole.iter().any(|f| at.strip_prefix(f).is_some_and(|below| below.starts_with('/')));
            for at in all.iter().filter(below).filter(|at| !is_agents(at) && ![STORE, VALUES, NODE].contains(&at.as_str())) {
                no(format!("{at} is a mount of somebody else, in a folder that is deleted"), &format!("unmount it, if that is meant: `umount {at}`"));
            }
        }
    }
    let cluster = joined.and_then(|j| j.network).map(|n| format!("nextgen.cluster={n}"));
    let kept = match machine::group() {
        Some(group) => look(group, cluster, ask.purge.is_some(), &mut no),
        None => Volumes::None,
    };
    if missing.is_empty() { Ok(kept) } else { Err(missing) }
}

/// Whose the volume group is, and for a purge, that nothing in it is anyone else's.
fn look(group: String, cluster: Option<String>, purge: bool, no: &mut dyn FnMut(String, &str)) -> Volumes {
    // After a `remove` the file of the volumes is no disk, and LVM does not see what is in it.
    let attached = if purge { group::attach() } else { Ok(false) };
    let attached = match attached {
        Ok(attached) => attached,
        Err(why) => {
            no(why, "without its file as a disk, what is in the volume group cannot be seen");
            return Volumes::None;
        }
    };
    let mut refused = false;
    let mut no = |what: String, fix: &str| {
        refused = true;
        no(what, fix);
    };
    let kept = match group::look(&group).as_deref() {
        Err(why) => {
            no(why.clone(), "without lvm2 the volumes cannot be taken off");
            Volumes::None
        }
        // A file that LVM finds no group in goes with the node's folder, so nothing of it stays.
        Ok([]) if group::is_clearing() || Path::new(VOLUMES).exists() => Volumes::None,
        Ok([]) => Volumes::Away(group.clone()),
        Ok([one]) if one.ours => {
            if purge && !one.whole {
                no(format!("a disk of the volume group {group} is not here, and nothing of it can be deleted"), &format!("connect it; or, if it is lost, `vgreduce --removemissing --force {group}`, which gives up the volumes on it"));
            } else if purge {
                match group::has(&group, cluster.as_deref()) {
                    // What cannot be seen is not deleted.
                    Err(why) => no(why, "see why with `lvs`, and try again"),
                    Ok(has) => has.others.iter().for_each(|other| no(format!("{other} is no volume of this cluster"), &format!("move it away, or `lvremove {other}` if nobody needs it"))),
                }
            }
            Volumes::Here { group: group.clone(), cluster }
        }
        Ok([_]) => {
            if purge {
                no(format!("the volume group {group} is not this platform's: it has no tag nextgen.group"), &format!("`vgchange --addtag nextgen.group {group}` says that it is; if it is not, take it out of {}", files::AGENT));
            }
            Volumes::None
        }
        Ok([_, _, ..]) => {
            no(format!("two volume groups here are called {group}, and which is this node's cannot be told"), "give the other one another name: `vgrename` takes its UUID, which `vgs -o +vg_uuid` shows");
            Volumes::None
        }
    };
    // Nothing was changed.
    if refused && attached {
        let _ = group::off(&group);
        let _ = group::detach();
    }
    kept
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

/// Every place where something is mounted, in the order in which it was.
fn mounts() -> Result<Vec<String>, String> {
    let all = fs::read_to_string("/proc/self/mountinfo").map_err(|e| format!("the mounts: {e}"))?;
    Ok(all.lines().filter_map(|l| l.split(' ').nth(4)).map(str::to_owned).collect())
}

/// Whether an agent mounts something there: the memory for secrets and what gVisor has in it, a volume,
/// a volume's snapshot while it is backed up, and an execution's own filesystem.
fn is_agents(at: &str) -> bool {
    let id = |name: &str| name.len() == 32 && name.bytes().all(|b| b.is_ascii_hexdigit());
    let below = |folder: &str| at.strip_prefix(folder).and_then(|b| b.strip_prefix('/')).map(|b| b.split('/').collect::<Vec<_>>());
    match (below(RUN).as_deref(), below(NODE).as_deref()) {
        (Some(["s"]), _) => true,
        (Some(["s", "x", e, "null-netns"]) | Some(["volumes" | "snapshots", e]), _) | (_, Some(["x", e, "f"])) => id(e),
        _ => false,
    }
}

/// Deletes these files, which may not be there, each with what a run left that was cut off while it put
/// it there.
fn delete(files: &[&str]) -> Result<(), String> {
    for file in files {
        for path in [(*file).to_owned(), format!("{file}.new")] {
            match fs::remove_file(&path) {
                Err(e) if e.kind() != ErrorKind::NotFound => return Err(format!("{path}: {e}")),
                Ok(()) | Err(_) => {}
            }
        }
    }
    Ok(())
}

/// Deletes a folder with all that is in it, and never what is mounted below it. `rm` goes down a tree of
/// any depth, which a program in one could have made. A folder that is a mount of its own stays, with
/// nothing in it, and is told.
fn delete_whole(folder: &str) -> Result<String, String> {
    match run("rm", &["-rf", "--one-file-system", "--", folder]) {
        Ok(_) => Ok(String::new()),
        Err(_) if machine::is_empty(folder) && mounts()?.iter().any(|at| at == folder) => Ok(is_mount(folder)),
        Err(why) => Err(why),
    }
}

fn is_mount(folder: &str) -> String {
    format!("; {folder} is a mount of its own, and stays")
}

/// Removes a folder of ours that is empty. What a person put there stays, and is told.
fn folder_goes(path: &str) -> Result<String, String> {
    match fs::remove_dir(path) {
        Ok(()) => Ok(String::new()),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(String::new()),
        Err(e) if e.kind() == ErrorKind::ResourceBusy => Ok(is_mount(path)),
        Err(e) if e.kind() == ErrorKind::DirectoryNotEmpty => {
            let holds = fs::read_dir(path).into_iter().flatten().flatten().map(|f| f.file_name().to_string_lossy().into_owned());
            Ok(format!("; {path} stays, with {} in it", holds.collect::<Vec<_>>().join(", ")))
        }
        Err(e) => Err(format!("{path}: {e}")),
    }
}

/// Every volume, its group, and what is left of them on its disks and in LVM. `stays`: which disks keep
/// data, and why.
fn volumes(kept: &Volumes, stays: &mut Vec<String>) -> Result<String, String> {
    const NOT_ALL: &str = "not all is gone, and the end of this says what stays";
    if let Volumes::Away(group) = kept {
        // LVM's own copy of what the group had stays too: with it a person can have the group back.
        stays.push(format!("the volume group {group} is not here, and nothing says that it was removed. What its disk has stays on it. With the disk back, `vgremove {group}`, `pvremove DISK` and `blkdiscard DISK` delete that"));
        return Ok(NOT_ALL.to_owned());
    }
    if let Volumes::Here { group, cluster } = kept {
        // The file of the node's own is a disk again for as long as this takes.
        group::attach()?;
        group::remove(group, cluster.as_deref())?;
    }
    let mut said = String::new();
    if group::is_clearing() {
        stays.extend(group::clear()?);
        said = group::detach()?;
    }
    if let Some(group) = machine::group() {
        group::forget(&group)?;
        // From here on this node has no group, so none is missed.
        files::put(files::AGENT, crate::agent_settings(false).as_bytes(), 0o644, None)?;
    }
    delete(&[VOLUMES])?;
    Ok(format!("{}{said}", if stays.is_empty() { "gone" } else { NOT_ALL }))
}
