//! A node's volumes: a volume group, a thick logical volume for each volume, its label, its file
//! system and its mount (ADR 0006). Plain blocking calls, each safe to repeat; the agent makes one
//! at a time.
//!
//! What a person's data rests on, whoever is killed when:
//!
//! - **Only a logical volume with the mark "being made" is ever formatted.** The one command that
//!   makes it gives it the whole label and the mark, and the mark goes once its file system and all that
//!   it is to begin with are on the disk: an empty folder, or what a backup holds. A volume that the
//!   store says was made is never formatted, mark or not.
//! - **What does not carry this cluster's label and the volume's identity is not touched**, whatever
//!   it is called.
//! - **Nothing is mounted, renamed or removed while its device is open.** Once our own mount is off,
//!   the kernel is the witness: a sandbox has the file system in a mount namespace of its own, so our
//!   `umount` succeeds while it still writes, and the kernel would then mount it once more without a
//!   word.
//! - **Only what is called set aside is removed**, what still has the mark, and a snapshot that a run of
//!   backups made.
//! - **A volume in use is suspended or frozen only through a [`Window`]**, so that no application waits
//!   for long, whoever is killed.
#![forbid(unsafe_code)]

mod disk;
pub mod freeze;
mod fs;
mod lvm;
pub mod restic;

pub use disk::{attach, file, make_group, reserve, try_group};
pub use freeze::Window;
pub use lvm::is_active;

use freeze::{Job, Member};
use lvm::{Label, Lv, Mark, Snapshot, Vg};
use ng_model::Id;
use ng_nodeproto::bounded::{Detail, Prefix};
use ng_nodeproto::v1::{Fault, Reason, Space, Tool, User, Volume};
use std::collections::{BTreeMap, BTreeSet};
use std::fs::File;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::thread::sleep;
use std::time::{Duration, Instant};

/// The seconds a tool has. `timeout` ends it then, also when the agent that started it is gone.
const TOOL_WITHIN: &str = "60";
/// How long a device may be open after our mount is off: what looks at every new device, such as
/// `udev`, has it for a moment.
const CLOSED_WITHIN: Duration = Duration::from_secs(2);
const LOOK_AGAIN: Duration = Duration::from_millis(50);
/// What a volume's logical volume is called, before its identity, and once it is set aside.
const HERE: &str = "ngv-";
const ASIDE: &str = "ngv-aside-";
const SNAPPED: &str = "a run of backups has a snapshot of it";
/// What its snapshot is called while a run of backups reads it.
const SNAPSHOT: &str = "ngsnap-";

/// The part of a volume that a snapshot of it may take, and the least: what the application writes
/// meanwhile has to fit.
const PART: u64 = 10;
const LEAST: u64 = 64 << 20;
/// How long the last flush before a freeze may take. A freeze flushes too, with the writers blocked, and
/// then nothing outside the kernel can end it.
pub const FLUSHED_WITHIN: Duration = Duration::from_secs(2);

/// The volume group of this node, and whose volumes it may touch there.
#[derive(Clone, Debug)]
pub struct Group {
    pub name: String,
    /// The cluster, as each label has it: its network's prefix, which comes from the root tenant's
    /// identity, so a store that starts anew has another.
    pub cluster: Prefix,
    /// The folder of the mount points, which only root enters: a program on a volume that root inside
    /// made a set-user one is out of every other user's reach.
    pub mounts: PathBuf,
}

/// What the group has of one volume of this cluster.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum There {
    /// It is being made: nobody was ever told that there is data.
    Unfinished,
    Made,
    Aside,
    /// It is of the copy that had this identity, and still called as that is.
    Became(Id),
    /// Part of it is on a disk that is not here.
    InPart,
}

/// The group at one moment.
#[derive(Clone, Debug)]
pub struct Seen {
    pub space: Space,
    /// Every volume with this cluster's label.
    pub volumes: BTreeMap<Id, There>,
    /// As LVM has them.
    all: Vec<Lv>,
}

fn hex(id: Id) -> String {
    id.0.iter().map(|b| format!("{b:02x}")).collect()
}

fn failed(what: &str, e: &dyn std::fmt::Display) -> Fault {
    Fault::internal(&format!("{what}: {e}"))
}

fn no(reason: Reason, why: &str) -> Fault {
    Fault { reason, detail: Some(Detail::new(why)) }
}

fn text(path: &Path) -> Result<&str, Fault> {
    path.to_str().ok_or_else(|| Fault::internal(&format!("{} is no text", path.display())))
}

/// Runs a tool to its end: its status, what it printed, and all it said. It reads nothing: its input
/// is the lock, which every tool that changes the machine holds as long as it runs. An agent that
/// starts waits for it, so no tool of an agent that was killed acts beside the next one.
fn end_of(name: &str, args: &[&str], lock: &File) -> std::io::Result<(i32, Vec<u8>, String)> {
    let mut command = Command::new("timeout");
    let out = command.args(["-s", "KILL", TOOL_WITHIN, name]).args(args).stdin(lock.try_clone()?).output()?;
    let said = String::from_utf8_lossy(&out.stderr).into_owned() + &String::from_utf8_lossy(&out.stdout);
    Ok((out.status.code().unwrap_or(-1), out.stdout, said.trim().to_owned()))
}

/// The same for one that has to succeed: what it printed.
fn run(tool: Tool, name: &str, args: &[&str], lock: &File) -> Result<Vec<u8>, Fault> {
    match end_of(name, args, lock).map_err(|e| failed(name, &e))? {
        (0, printed, _) => Ok(printed),
        (exit, _, said) => Err(no(Reason::Tool { tool, exit }, &format!("{name}: {said}"))),
    }
}

/// The room in a group, as it is without the snapshots of a run of backups: they go when that ends, and
/// what is set aside is not to be pushed out by one. None: it is not here.
pub fn space(group: &str, lock: &File) -> Result<Option<Space>, Fault> {
    let Some(vg) = lvm::group(group, lock)? else { return Ok(None) };
    let free = lvm::snapshots(group, lock)?.iter().fold(vg.free, |free, s| free.saturating_add(s.bytes)).min(vg.size);
    Ok(Some(Space { used: vg.size - free, free }))
}

/// What came of a run's frozen part.
#[derive(Debug)]
pub struct Taken {
    /// Just before the first volume was held still, by [`freeze::now_ms`].
    pub from_ms: u64,
    pub held_ms: u64,
    /// Those that have no snapshot, each with why. All others have one, and all of them are of one
    /// instant.
    pub without: BTreeMap<Id, Fault>,
}

impl Group {
    /// What is in the group. None: it is not here, as after a boot whose disks are slow, and nothing
    /// can be said of any volume.
    pub fn look(&self, lock: &File) -> Result<Option<Seen>, Fault> {
        let Some(space) = space(&self.name, lock)? else { return Ok(None) };
        let (mut volumes, all) = (BTreeMap::new(), lvm::volumes(&self.name, lock)?);
        for lv in &all {
            let became = lv.became().filter(|_| lv.label.cluster == Some(self.cluster));
            if let Some((was, now)) = became {
                // What a report says of the copy is what it is called, until that is not so any more.
                volumes.entry(was).or_insert(There::Aside);
                volumes.entry(now).or_insert(if lv.partial { There::InPart } else { There::Became(was) });
            }
            let Some(id) = self.ours(lv) else { continue };
            let there = match lv.label.mark {
                _ if lv.partial => There::InPart,
                _ if lv.name.starts_with(ASIDE) => There::Aside,
                Mark::BeingMade => There::Unfinished,
                Mark::None => There::Made,
            };
            // Of one that is here twice, what an instance may have goes before what was set aside.
            if there != There::Aside || !volumes.contains_key(&id) {
                volumes.insert(id, there);
            }
        }
        Ok(Some(Seen { space, volumes, all }))
    }

    /// The volume of this cluster that a logical volume is.
    fn ours(&self, lv: &Lv) -> Option<Id> {
        lv.identity().filter(|_| lv.label.cluster == Some(self.cluster))
    }

    /// The logical volume of this volume, set aside or not. None: there is none. An error: what is
    /// there under its name is not the volume.
    fn find(&self, id: Id, before: &str, all: Vec<Lv>) -> Result<Option<Lv>, Fault> {
        let name = format!("{before}{}", hex(id));
        let Some(lv) = all.into_iter().find(|lv| lv.name == name) else { return Ok(None) };
        if self.ours(&lv) != Some(id) {
            return Err(no(Reason::VolumeForeign { volume: id }, &format!("{}/{name} has not this volume's label: {:?}", self.name, lv.label.text)));
        }
        if lv.partial {
            return Err(Fault::internal(&format!("{name} is on a disk of the volume group {} that is not here", self.name)));
        }
        Ok(Some(lv))
    }

    /// The same, as LVM has it now.
    fn now(&self, id: Id, before: &str, lock: &File) -> Result<Option<Lv>, Fault> {
        self.find(id, before, lvm::volumes(&self.name, lock)?)
    }

    fn missing(&self, id: Id, why: &str) -> Fault {
        no(Reason::VolumeMissing { volume: id }, &format!("volume group {}: {why}", self.name))
    }

    /// Makes the volume, or goes on making it, or finds it made. Nothing of it is mounted after.
    pub fn make(&self, v: &Volume, lock: &File) -> Result<(), Fault> {
        match self.begin(v, lock)? {
            None => Ok(()),
            Some(_) => self.finish(v.id, lock),
        }
    }

    /// An empty file system for a volume that is not made yet, which stays mounted: the folder of its
    /// data. None: it is made, and nothing is done to it. What an earlier try left in it is gone. It
    /// keeps its mark until [`Group::finish`], so an agent that is killed before begins again here.
    pub fn begin(&self, v: &Volume, lock: &File) -> Result<Option<PathBuf>, Fault> {
        let lv = match self.now(v.id, HERE, lock)? {
            Some(lv) if lv.label.mark == Mark::None => return Ok(None),
            Some(_) if v.existing => return Err(self.missing(v.id, "what is there was never made whole, and holds nothing")),
            Some(lv) => lv,
            None if v.existing => return Err(self.missing(v.id, &format!("there is no {HERE}{}", hex(v.id)))),
            None => self.create(v, lock)?,
        };
        let uuid = lv.label.fs.as_deref().ok_or_else(|| Fault::internal(&format!("the label of {} names no file system", lv.name)))?;
        let device = self.closed(&lv, v.id, lock)?;
        // `nodiscard`: it would give the blocks back that a group on a file has reserved.
        run(Tool::MkfsExt4, "mkfs.ext4", &["-q", "-m0", "-E", "nodiscard", "-U", uuid, text(&device)?], lock)?;
        let at = self.put(v.id, &device, lock)?;
        let made = fs::make_data(&at).map_err(|e| failed("the folder of its data", &e));
        if made.is_err() {
            self.off(v.id)?;
        }
        made.map(Some)
    }

    /// Ends what [`Group::begin`] began, once all that the volume is to hold was written into it: that is
    /// on the disk before the mark goes.
    pub fn finish(&self, id: Id, lock: &File) -> Result<(), Fault> {
        let at = self.at(id);
        // Of a mount that is not there any more nothing would be flushed, and nobody would hear of it.
        if !fs::is_mounted(&at) {
            return Err(Fault::internal("its file system is not mounted any more"));
        }
        let kept = fs::flush(&at).map_err(|e| failed("writing what is not written yet", &e)).and_then(|()| self.failing(id).map_or(Ok(()), Err));
        self.off(id)?;
        kept?;
        let lv = self.now(id, HERE, lock)?.ok_or_else(|| self.missing(id, "it went while it was made"))?;
        // The last step: from here on it is never formatted.
        lvm::unmark(&self.name, &lv, lock)
    }

    /// A new logical volume, with its whole label and the mark.
    fn create(&self, v: &Volume, lock: &File) -> Result<Lv, Fault> {
        let vg = lvm::group(&self.name, lock)?.ok_or_else(|| Fault::internal("the volume group is not here"))?;
        let another = |lv: &Lv| lv.label.name.as_deref() == Some(&v.name) && lv.label.cluster != Some(self.cluster) && !lv.name.starts_with(ASIDE);
        if let Some(other) = lvm::volumes(&self.name, lock)?.into_iter().find(another) {
            let why = format!("{}/{} is {} of another store: {}", self.name, other.name, v.name, other.label.text);
            return Err(no(Reason::VolumeForeign { volume: v.id }, &why));
        }
        let need = v.bytes.div_ceil(vg.extent).saturating_mul(vg.extent);
        if need > vg.free {
            return Err(no(Reason::VolumeNoRoom { volume: v.id, need, free: vg.free }, &format!("volume group {}", self.name)));
        }
        let uuid = std::fs::read_to_string("/proc/sys/kernel/random/uuid").map_err(|e| failed("a number for its file system", &e))?;
        let name = format!("{HERE}{}", hex(v.id));
        lvm::create(&self.name, &name, need, &Label::of(v.id, self.cluster, &v.name, uuid.trim())?, lock)?;
        self.now(v.id, HERE, lock)?.ok_or_else(|| Fault::internal(&format!("{name} is not there after it was made")))
    }

    /// Whether an instance may be given it: it is here, it is this volume, and its file system is the
    /// one that was made for it, with no error on record. It is only read, so it may be in use.
    pub fn check(&self, id: Id, seen: &Seen, lock: &File) -> Result<(), Fault> {
        let lv = self.whole(id, seen.all.clone())?;
        self.sound(&lv, id, lock).map(|_| ())
    }

    fn whole(&self, id: Id, all: Vec<Lv>) -> Result<Lv, Fault> {
        match self.find(id, HERE, all)? {
            Some(lv) if lv.label.mark == Mark::None => Ok(lv),
            Some(_) => Err(Fault::internal("it is not made yet")),
            None => Err(self.missing(id, &format!("there is no {HERE}{}", hex(id)))),
        }
    }

    /// Its device, once the file system on it is seen to be sound. One that is not there, or is
    /// another, is a failure and not a loss: the volume is here, and may hold what somebody can mend.
    fn sound(&self, lv: &Lv, id: Id, lock: &File) -> Result<PathBuf, Fault> {
        let device = lvm::device(&self.name, lv, lock)?;
        let why = match fs::look(&device).map_err(|e| failed("reading its file system", &e))? {
            None => "holds no ext4 file system".to_owned(),
            Some(on) if Some(&on.uuid) != lv.label.fs.as_ref() => format!("holds the file system {}, and its label names {:?}", on.uuid, lv.label.fs),
            Some(on) if on.failed => "has a file system that has recorded an error".to_owned(),
            Some(_) => return Ok(device),
        };
        Err(no(Reason::VolumeFailed { volume: id }, &format!("{}/{} {why}, and nothing repairs it by itself", self.name, lv.name)))
    }

    /// Mounts it for an instance that starts as this user, and gives the folder that it gets. Its
    /// owner on the disk is the user's own number: the instance's mount maps it.
    pub fn mount(&self, id: Id, user: User, lock: &File) -> Result<PathBuf, Fault> {
        let lv = self.whole(id, lvm::volumes(&self.name, lock)?)?;
        self.closed(&lv, id, lock)?;
        let at = self.put(id, &self.sound(&lv, id, lock)?, lock)?;
        // The journal was played by the mount, and may have brought an error with it.
        let given = match fs::failing(&at) {
            Some(why) => Err(no(Reason::VolumeFailed { volume: id }, &why)),
            None => fs::give_data(&at, user.uid.get(), user.gid.get()).map_err(|e| failed("the folder of its data", &e)),
        };
        if given.is_err() {
            self.off(id)?;
        }
        given
    }

    fn put(&self, id: Id, device: &Path, lock: &File) -> Result<PathBuf, Fault> {
        let at = self.at(id);
        fs::make_point(&at).map_err(|e| failed("its mount point", &e))?;
        match run(Tool::Mount, "mount", &["-t", "ext4", "-o", fs::OPTIONS, text(device)?, text(&at)?], lock) {
            Ok(_) => Ok(at),
            Err(Fault { detail, .. }) => Err(Fault { reason: Reason::VolumeFailed { volume: id }, detail }),
        }
    }

    fn at(&self, id: Id) -> PathBuf {
        self.mounts.join(hex(id))
    }

    /// Every volume that is mounted at our place for it.
    pub fn mounted(&self) -> Vec<Id> {
        let all = std::fs::read_dir(&self.mounts).into_iter().flatten().flatten();
        let id = |name: String| serde_json::from_value::<Id>(name.into()).ok();
        all.filter_map(|e| id(e.file_name().into_string().ok()?)).filter(|id| fs::is_mounted(&self.at(*id))).collect()
    }

    /// Why its file system, which is mounted, is not to be trusted any more. None: no error.
    pub fn failing(&self, id: Id) -> Option<Fault> {
        fs::failing(&self.at(id)).map(|why| no(Reason::VolumeFailed { volume: id }, &why))
    }

    /// Takes our own mount off, and no more: another namespace may have it still.
    fn off(&self, id: Id) -> Result<(), Fault> {
        // Never lazily, which would hide what still has it.
        fs::unmount(&self.at(id)).map_err(|e| no(Reason::VolumeHeld { volume: id }, &format!("our mount of it does not go: {e}")))
    }

    /// Unmounts it, and sees that nobody has it any more. An error: it is held.
    pub fn unmount(&self, id: Id, lock: &File) -> Result<(), Fault> {
        self.off(id)?;
        match lvm::volumes(&self.name, lock) {
            Ok(all) => all.iter().filter(|lv| self.ours(lv) == Some(id)).try_for_each(|lv| self.nobody_has(lv, id, lock)),
            // The group may not be here yet, as after a boot. Then nobody has anything of it.
            Err(e) => if is_active(id) { Err(e) } else { Ok(()) },
        }
    }

    /// Its device, with nobody at it: neither we nor anyone else. Nothing is done to one that is open.
    ///
    /// **It is a new one each time.** The kernel counts the freezes of a device, and mounts none that has
    /// one. After a run of backups that count stays at one for good: LVM's own freeze ends inside of ours,
    /// the file system says that another is left, and the kernel takes that for a thaw that failed
    /// (`bdev_thaw` in Linux 6.8 and 7.0). Whoever has it mounted notices nothing, and the next mount is
    /// refused. A device that was made anew has no freeze.
    fn closed(&self, lv: &Lv, id: Id, lock: &File) -> Result<PathBuf, Fault> {
        self.off(id)?;
        self.nobody_has(lv, id, lock)?;
        if lv.snapped {
            return Err(no(Reason::VolumeHeld { volume: id }, SNAPPED));
        }
        lvm::deactivate(&self.name, lv, lock)?;
        lvm::device(&self.name, &Lv { active: false, ..lv.clone() }, lock)
    }

    /// The witness: the kernel's own count of who has the device open, in any namespace.
    fn nobody_has(&self, lv: &Lv, id: Id, lock: &File) -> Result<(), Fault> {
        // One that is not active has no device to open, and LVM has no answer for it.
        if !is_active(id) {
            return Ok(());
        }
        let until = Instant::now() + CLOSED_WITHIN;
        while lvm::is_open(&self.name, &lv.name, lock)? {
            if Instant::now() > until {
                let why = format!("{}/{} is open, and not by a mount of ours", self.name, lv.name);
                return Err(no(Reason::VolumeHeld { volume: id }, &why));
            }
            sleep(LOOK_AGAIN);
        }
        Ok(())
    }

    /// Keeps it aside, with all it holds. Safe on one that is aside, or that never was.
    pub fn set_aside(&self, id: Id, lock: &File) -> Result<(), Fault> {
        self.rename(id, HERE, ASIDE, lock)
    }

    /// Takes one back that was set aside.
    pub fn take_back(&self, id: Id, lock: &File) -> Result<(), Fault> {
        self.rename(id, ASIDE, HERE, lock)
    }

    fn rename(&self, id: Id, from: &str, to: &str, lock: &File) -> Result<(), Fault> {
        let Some(lv) = self.now(id, from, lock)? else { return Ok(()) };
        self.leave(&lv, id, lock)?;
        self.call(&lv, &format!("{to}{}", hex(id)), lock)
    }

    /// Takes its device away, with nobody at it: neither we nor anyone else. LVM itself renames one that
    /// is open. Whoever mounts it next, a person by hand too, gets a new device (see `closed`).
    fn leave(&self, lv: &Lv, id: Id, lock: &File) -> Result<(), Fault> {
        if lv.snapped {
            return Err(no(Reason::VolumeHeld { volume: id }, SNAPPED));
        }
        self.off(id)?;
        self.nobody_has(lv, id, lock)?;
        lvm::deactivate(&self.name, lv, lock)
    }

    fn call(&self, lv: &Lv, name: &str, lock: &File) -> Result<(), Fault> {
        run(Tool::Lvm, "lvrename", &["-q", &self.name, &lv.name, name], lock).map(|_| ())
    }

    /// Has a copy that was set aside here become this volume. Nothing is copied.
    ///
    /// **First its label says so, and then its name.** Between the two it is called as the copy and is not
    /// it: nothing takes it for the copy any more, to remove it or for another volume, and nothing for the
    /// volume, to mount it or to say that it is made. Whoever finds it so goes on.
    pub fn become_of(&self, v: &Volume, copy: Id, lock: &File) -> Result<(), Fault> {
        self.become_called(v, copy, HERE, lock)
    }

    /// The same for a volume that was deleted meanwhile: the copy is one of that volume then.
    pub fn stay_aside(&self, v: &Volume, copy: Id, lock: &File) -> Result<(), Fault> {
        self.become_called(v, copy, ASIDE, lock)
    }

    fn become_called(&self, v: &Volume, copy: Id, to: &str, lock: &File) -> Result<(), Fault> {
        let name = format!("{ASIDE}{}", hex(copy));
        let lv = lvm::volumes(&self.name, lock)?.into_iter().find(|lv| lv.name == name);
        let lv = lv.ok_or_else(|| self.missing(v.id, &format!("there is no {name}, which it is to become of")))?;
        let is_copy = self.ours(&lv) == Some(copy);
        let is_ours = is_copy || lv.became() == Some((copy, v.id)) && lv.label.cluster == Some(self.cluster);
        if !is_ours || lv.label.name.as_deref() != Some(&v.name) {
            return Err(no(Reason::VolumeForeign { volume: v.id }, &format!("{}/{name} is not the copy of {} that it is to become of: {:?}", self.name, v.name, lv.label.text)));
        }
        if lv.partial {
            return Err(Fault::internal(&format!("{name} is on a disk of the volume group {} that is not here", self.name)));
        }
        if lv.label.mark == Mark::BeingMade {
            return Err(self.missing(v.id, &format!("{name} was never made whole, and holds nothing")));
        }
        self.leave(&lv, copy, lock)?;
        if is_copy {
            lvm::relabel(&self.name, &lv, copy, v.id, lock)?;
        }
        self.call(&lv, &format!("{to}{}", hex(v.id)), lock)
    }

    /// Removes a copy that was set aside, for good. One that is not called that stays.
    pub fn remove(&self, id: Id, lock: &File) -> Result<(), Fault> {
        self.now(id, ASIDE, lock)?.map_or(Ok(()), |lv| self.drop(&lv, id, lock))
    }

    /// Removes one that was never made whole: nobody was ever told that it holds something. One that
    /// was stays.
    pub fn give_up(&self, id: Id, lock: &File) -> Result<(), Fault> {
        match self.now(id, HERE, lock)? {
            Some(lv) if lv.label.mark == Mark::BeingMade => self.drop(&lv, id, lock),
            _ => Ok(()),
        }
    }

    fn drop(&self, lv: &Lv, id: Id, lock: &File) -> Result<(), Fault> {
        if !lv.plain {
            return Err(Fault::internal(&format!("{} is not a plain logical volume, and is not removed", lv.name)));
        }
        self.off(id)?;
        self.nobody_has(lv, id, lock)?;
        run(Tool::Lvm, "lvremove", &["-q", "-y", &format!("{}/{}", self.name, lv.name)], lock).map(|_| ())
    }

    // ---- What a run of backups does. ----

    fn snapshot_at(&self, id: Id) -> PathBuf {
        self.mounts.with_file_name("snapshots").join(hex(id))
    }

    fn member(&self, id: Id) -> Member {
        Member { origin: format!("{HERE}{}", hex(id)), snapshot: format!("{SNAPSHOT}{}", hex(id)), at: self.at(id) }
    }

    /// Runs a command that suspends this volume. Of one that the kernel has no device of, nobody waits.
    fn suspends(&self, id: Id, call: Vec<String>, window: &Window, lock: &File) -> Result<(), Fault> {
        if !is_active(id) {
            let words: Vec<&str> = call.iter().map(String::as_str).collect();
            let (name, args) = words.split_first().ok_or_else(|| Fault::internal("no command"))?;
            return run(Tool::Lvm, name, args, lock).map(|_| ());
        }
        let job = Job { group: self.name.clone(), members: vec![self.member(id)], freezes: false, calls: vec![call] };
        match window.through(job, lock)?.why {
            None => Ok(()),
            Some(why) => Err(no(Reason::Tool { tool: Tool::Lvm, exit: -1 }, &why)),
        }
    }

    /// Removes every snapshot of this cluster's volumes but those of this run, and mends what a command
    /// that was killed has left in the kernel. Nothing of another run may be in use any more.
    ///
    /// A removal that is killed after LVM has written it down leaves the volume on the device below it, as
    /// if the snapshot were there still. The application notices nothing, but LVM then calls the volume
    /// neither active nor open. `lvchange --refresh` mends that, once the snapshot is gone.
    pub fn sweep(&self, but: Option<Id>, window: &Window, lock: &File) -> Result<(), Fault> {
        window.settle(lock)?;
        let mut why = None;
        for _ in 0..3 {
            let goes: Vec<Snapshot> = lvm::snapshots(&self.name, lock)?.into_iter().filter(|s| s.cluster == Some(self.cluster) && Some(s.run) != but).collect();
            let left = self.left(lock)?;
            if goes.is_empty() && left.is_empty() {
                return Ok(());
            }
            for s in goes {
                why = self.drop_snapshot(s.volume, window, lock).err().or(why);
            }
            for id in left {
                let of_it = self.layers(id);
                // The upper first. One that is in use stays, which is what the kernel says of the lowest.
                for name in &of_it {
                    let _ = end_of("dmsetup", &["remove", name], lock);
                }
                if self.left(lock)?.contains(&id) {
                    why = self.suspends(id, lvm::refresh(&self.name, id), window, lock).err().or(why);
                    let _ = end_of("dmsetup", &["remove", &of_it[2]], lock);
                }
            }
        }
        Err(why.unwrap_or_else(|| Fault::internal("a snapshot does not go")))
    }

    /// The devices that a snapshot of this volume has besides the volume's own, the upper first.
    fn layers(&self, id: Id) -> [String; 3] {
        let [real, cow, _, snapshot] = freeze::devices(&self.name, &self.member(id));
        [snapshot, cow, real]
    }

    /// The volumes of this cluster that the kernel has such a device of, where LVM has no snapshot.
    fn left(&self, lock: &File) -> Result<BTreeSet<Id>, Fault> {
        let states = freeze::device_states(Some(lock)).map_err(|e| Fault::internal(&e))?;
        let all = lvm::volumes(&self.name, lock)?;
        let plain = all.iter().filter(|lv| lv.plain && !lv.snapped).filter_map(|lv| self.ours(lv));
        Ok(plain.filter(|id| self.layers(*id).iter().any(|name| states.contains_key(name))).collect())
    }

    /// Writes what these volumes have not written yet, those that are mounted. How long it took.
    pub fn flush(&self, volumes: &[Id]) -> Result<Duration, Fault> {
        let began = Instant::now();
        for id in volumes.iter().filter(|id| fs::is_mounted(&self.at(**id))) {
            fs::flush(&self.at(*id)).map_err(|e| failed("writing what is not written yet", &e))?;
        }
        Ok(began.elapsed())
    }

    /// A snapshot of each of these volumes, all of one instant, or none. One that cannot have one fails by
    /// itself, before anything is held still. Every application waits meanwhile, and no longer than 10 s.
    pub fn take_snapshots(&self, run: Id, volumes: &[Id], window: &Window, lock: &File) -> Result<Taken, Fault> {
        self.sweep(None, window, lock)?;
        let mut vg = lvm::group(&self.name, lock)?.ok_or_else(|| Fault::internal("the volume group is not here"))?;
        let all = lvm::volumes(&self.name, lock)?;
        let (mut without, mut calls, mut members, mut only_now) = (BTreeMap::new(), Vec::new(), Vec::new(), Vec::new());
        for id in volumes {
            let was = fs::is_mounted(&self.at(*id));
            match self.room(*id, &all, &mut vg).and_then(|bytes| self.mounted_for_it(*id, &all, lock).map(|()| bytes)) {
                Ok(bytes) => {
                    calls.push(lvm::snapshot(&self.name, *id, self.cluster, run, bytes));
                    members.push(*id);
                    only_now.extend((!was).then_some(*id));
                }
                Err(why) => _ = without.insert(*id, why),
            }
        }
        let taken = if members.is_empty() { Ok((freeze::now_ms(), 0)) } else { self.freeze(&members, calls, window, lock) };
        // Whatever came of it. One that does not go is taken off by the next look at the volumes.
        for id in only_now {
            if let Err(e) = self.unmount(id, lock) {
                eprintln!("ng-agent: a volume that was mounted for its snapshot: {e:?}");
            }
        }
        taken.map(|(from_ms, held_ms)| Taken { from_ms, held_ms, without })
    }

    /// The room that a snapshot of it takes, which is then no longer free.
    fn room(&self, id: Id, all: &[Lv], vg: &mut Vg) -> Result<u64, Fault> {
        let lv = self.whole(id, all.to_vec())?;
        let need = (lv.bytes / PART).max(LEAST).div_ceil(vg.extent).saturating_mul(vg.extent);
        if need > vg.free {
            return Err(no(Reason::VolumeNoRoom { volume: id, need, free: vg.free }, &format!("for its snapshot, in the volume group {}", self.name)));
        }
        vg.free -= need;
        Ok(need)
    }

    /// Mounts one that nobody has, so that its journal is played: a snapshot of it could not be read else.
    fn mounted_for_it(&self, id: Id, all: &[Lv], lock: &File) -> Result<(), Fault> {
        if !fs::is_mounted(&self.at(id)) {
            let lv = self.whole(id, all.to_vec())?;
            self.closed(&lv, id, lock)?;
            self.put(id, &self.sound(&lv, id, lock)?, lock)?;
        }
        self.failing(id).map_or(Ok(()), Err)
    }

    fn freeze(&self, volumes: &[Id], calls: Vec<Vec<String>>, window: &Window, lock: &File) -> Result<(u64, u64), Fault> {
        let took = self.flush(volumes)?;
        if took > FLUSHED_WITHIN {
            return Err(no(Reason::NotFrozen, &format!("nothing was frozen: what was not written yet took {} ms just before", took.as_millis())));
        }
        let job = Job { group: self.name.clone(), members: volumes.iter().map(|id| self.member(*id)).collect(), freezes: true, calls };
        let over = window.through(job, lock)?;
        match over.why {
            None => Ok((over.from_ms, over.held_ms)),
            Some(why) => Err(no(Reason::NotFrozen, &why)),
        }
    }

    /// Mounts a snapshot to be read, and gives the folder of the data in it.
    pub fn open_snapshot(&self, id: Id, lock: &File) -> Result<PathBuf, Fault> {
        let name = format!("{SNAPSHOT}{}", hex(id));
        let device = lvm::named(&self.name, &name)?;
        let at = self.snapshot_at(id);
        fs::make_point(&at).map_err(|e| failed("a snapshot's mount point", &e))?;
        // Without `noload`: a journal that has something in it is of no frozen file system.
        let refused = |Fault { detail, .. }: Fault| no(Reason::Unreadable { volume: id }, &format!("its snapshot cannot be mounted: {}", detail.map(|d| d.to_string()).unwrap_or_default()));
        run(Tool::Mount, "mount", &["-t", "ext4", "-o", fs::READ_ONLY, text(&device)?, text(&at)?], lock).map_err(refused)?;
        fs::data(&at).map_err(|e| no(Reason::Unreadable { volume: id }, &format!("the folder of its data: {e}")))
    }

    /// The volumes whose snapshot of this run still holds all that it did. One that is more than half full
    /// is made larger, if there is room.
    pub fn look_after(&self, run: Id, window: &Window, lock: &File) -> Result<BTreeSet<Id>, Fault> {
        let mut whole = BTreeSet::new();
        for s in lvm::snapshots(&self.name, lock)?.into_iter().filter(|s| s.cluster == Some(self.cluster) && s.run == run) {
            let Some(used) = s.used else { continue };
            // One as large as its volume holds whatever is written to that.
            if used > 50.0 && s.bytes < s.of && lvm::group(&self.name, lock)?.is_some_and(|vg| vg.free >= s.bytes) {
                // What one holds whose extension was cut off, nobody has looked into. It counts as full.
                if let Err(e) = self.suspends(s.volume, lvm::extend_snapshot(&self.name, &s.name, s.bytes * 2), window, lock) {
                    eprintln!("ng-agent: a snapshot that is half full was not made larger: {e:?}");
                    continue;
                }
            }
            whole.insert(s.volume);
        }
        Ok(whole)
    }

    /// Takes the mount of a snapshot off, and removes it.
    pub fn drop_snapshot(&self, id: Id, window: &Window, lock: &File) -> Result<(), Fault> {
        fs::unmount(&self.snapshot_at(id)).map_err(|e| failed("a snapshot's mount", &e))?;
        let name = format!("{SNAPSHOT}{}", hex(id));
        // The namespace of the program that read it may take a moment to go.
        let until = Instant::now() + CLOSED_WITHIN;
        while lvm::is_open(&self.name, &name, lock)? && Instant::now() < until {
            sleep(LOOK_AGAIN);
        }
        self.suspends(id, lvm::remove_snapshot(&self.name, &name), window, lock)
    }

    /// Takes the mount of every snapshot off.
    pub fn close_snapshots(&self) -> std::io::Result<()> {
        let all = std::fs::read_dir(self.mounts.with_file_name("snapshots")).into_iter().flatten().flatten();
        all.map(|e| e.path()).try_for_each(|at| fs::unmount(&at))
    }
}
