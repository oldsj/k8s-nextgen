//! A node's volumes: a volume group, a thick logical volume for each volume, its label, its file
//! system and its mount (ADR 0006). Plain blocking calls, each safe to repeat; the agent makes one
//! at a time.
//!
//! What a person's data rests on, whoever is killed when:
//!
//! - **Only a logical volume with the mark "being made" is ever formatted.** The one command that
//!   makes it gives it the whole label and the mark, and the mark goes once its file system and the
//!   folder in it are on the disk. A volume that the store says was made is never formatted, mark or
//!   not.
//! - **What does not carry this cluster's label and the volume's identity is not touched**, whatever
//!   it is called.
//! - **Nothing is mounted, renamed or removed while its device is open.** Once our own mount is off,
//!   the kernel is the witness: a sandbox has the file system in a mount namespace of its own, so our
//!   `umount` succeeds while it still writes, and the kernel would then mount it once more without a
//!   word.
//! - **Only what is called set aside is removed.**
#![forbid(unsafe_code)]

mod disk;
mod fs;
mod lvm;

pub use disk::{attach, file, make_group, reserve, try_group};
pub use lvm::is_active;

use lvm::{Label, Lv, Mark};
use ng_model::Id;
use ng_nodeproto::bounded::{Detail, Prefix};
use ng_nodeproto::v1::{Fault, Reason, Space, Tool, User, Volume};
use std::collections::BTreeMap;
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

/// The room in a group. None: it is not here.
pub fn space(group: &str, lock: &File) -> Result<Option<Space>, Fault> {
    Ok(lvm::group(group, lock)?.map(|vg| Space { used: vg.size.saturating_sub(vg.free), free: vg.free }))
}

impl Group {
    /// What is in the group. None: it is not here, as after a boot whose disks are slow, and nothing
    /// can be said of any volume.
    pub fn look(&self, lock: &File) -> Result<Option<Seen>, Fault> {
        let Some(space) = space(&self.name, lock)? else { return Ok(None) };
        let (mut volumes, all) = (BTreeMap::new(), lvm::volumes(&self.name, lock)?);
        for lv in &all {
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
        let lv = match self.now(v.id, HERE, lock)? {
            Some(lv) if lv.label.mark == Mark::None && !cfg!(feature = "break-label") => return Ok(()),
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
        self.off(v.id)?;
        made?;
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

    /// Its device, once the file system on it is seen to be sound.
    fn sound(&self, lv: &Lv, id: Id, lock: &File) -> Result<PathBuf, Fault> {
        let device = lvm::device(&self.name, lv, lock)?;
        match fs::look(&device).map_err(|e| failed("reading its file system", &e))? {
            None => Err(self.missing(id, &format!("{} holds no ext4 file system", lv.name))),
            Some(on) if Some(&on.uuid) != lv.label.fs.as_ref() => {
                Err(self.missing(id, &format!("{} holds the file system {}, and its label names {:?}", lv.name, on.uuid, lv.label.fs)))
            }
            Some(on) if on.failed => {
                let why = format!("the file system on {}/{} has recorded an error, and nothing repairs it by itself", self.name, lv.name);
                Err(no(Reason::VolumeFailed { volume: id }, &why))
            }
            Some(_) => Ok(device),
        }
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
    fn closed(&self, lv: &Lv, id: Id, lock: &File) -> Result<PathBuf, Fault> {
        self.off(id)?;
        let device = lvm::device(&self.name, lv, lock)?;
        self.nobody_has(lv, id, lock)?;
        Ok(device)
    }

    /// The witness: the kernel's own count of who has the device open, in any namespace.
    fn nobody_has(&self, lv: &Lv, id: Id, lock: &File) -> Result<(), Fault> {
        if cfg!(feature = "break-witness") {
            return Ok(());
        }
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
        self.off(id)?;
        // LVM itself renames one that is open.
        self.nobody_has(&lv, id, lock)?;
        run(Tool::Lvm, "lvrename", &["-q", &self.name, &lv.name, &format!("{to}{}", hex(id))], lock).map(|_| ())
    }

    /// Removes a copy that was set aside, for good. One that is not called that stays.
    pub fn remove(&self, id: Id, lock: &File) -> Result<(), Fault> {
        let Some(lv) = self.now(id, ASIDE, lock)? else { return Ok(()) };
        if !lv.plain {
            return Err(Fault::internal(&format!("{} is not a plain logical volume, and is not removed", lv.name)));
        }
        self.nobody_has(&lv, id, lock)?;
        run(Tool::Lvm, "lvremove", &["-q", "-y", &format!("{}/{}", self.name, lv.name)], lock).map(|_| ())
    }
}
