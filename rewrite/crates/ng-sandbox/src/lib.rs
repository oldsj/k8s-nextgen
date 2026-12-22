//! One execution on a node: its OCI spec, `runsc`, its cgroup, its user range, its records and its
//! output (ADR 0013). Plain blocking calls, each safe to repeat; the agent calls them from one
//! worker for each instance.
//!
//! This is the seam: the calls answer "declared, not built" until B1.
#![forbid(unsafe_code)]

use ng_model::Id;
use ng_nodeproto::v1::{ExecId, Exit, Fault, User, Variable};
use std::num::NonZeroU32;
use std::path::PathBuf;
use std::time::Duration;

/// Where this node keeps things. The same folders in every call.
#[derive(Clone, Debug)]
pub struct Dirs {
    /// Kept over a restart: records, output, overlays.
    pub state: PathBuf,
    /// Gone at a restart: sockets, and files that hold secrets.
    pub run: PathBuf,
    /// The bundle's programs, `runsc` and `ng-super` among them.
    pub programs: PathBuf,
}

/// Everything one execution is started with. The image's own command, environment and user have
/// been put in where the instance names none.
#[derive(Clone, Debug)]
pub struct Execution {
    pub id: ExecId,
    pub instance: Id,
    pub generation: u64,
    /// The image as one file.
    pub image: PathBuf,
    pub argv: Vec<String>,
    pub env: Vec<Variable>,
    /// The folder inside it starts in.
    pub folder: String,
    /// As the application sees it. Past the range's end only where no mount is a volume or a
    /// secret's file: `start` answers `UserRange` otherwise.
    pub user: User,
    pub range: UserRange,
    pub limits: Limits,
    pub mounts: Vec<Mount>,
    /// Its network namespace, made by `ng-nodenet`.
    pub netns: PathBuf,
}

/// The 65536 users of the node that an instance's users 0 to 65535 are. No two instances share
/// one, and user 0 inside is no one outside.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct UserRange(u32);

impl UserRange {
    /// The first range starts here, above every user a distribution gives out.
    pub const FIRST: u32 = 1_000_000_000;
    pub const SIZE: u32 = 65_536;

    /// The range at `slot`, counted from 0. `None` when it would pass the last user number that
    /// a signed 32-bit reader takes.
    pub fn at(slot: u32) -> Option<UserRange> {
        let start = slot.checked_mul(UserRange::SIZE)?.checked_add(UserRange::FIRST)?;
        (start <= i32::MAX.cast_unsigned() - UserRange::SIZE).then_some(UserRange(start))
    }

    /// The node's number of the instance's user 0.
    pub fn start(self) -> u32 {
        self.0
    }
}

/// The limits of its own cgroup, all written before anything runs in it, and of its overlay.
#[derive(Clone, Copy, Debug)]
pub struct Limits {
    pub memory: u64,
    pub processes: u32,
    pub cpu: Cpu,
    /// The most bytes it may write outside its volumes.
    pub overlay: u64,
}

#[derive(Clone, Copy, Debug)]
pub struct Cpu {
    /// Its part when others want the CPU too, against theirs: `cpu.weight`, 1 to 10000.
    pub weight: NonZeroU32,
    /// The most it gets when no one else wants it, in thousandths of a CPU. None: all there is.
    pub most: Option<NonZeroU32>,
}

/// What is put into an instance over its image. `to` is a path inside it.
#[derive(Clone, Debug)]
pub enum Mount {
    /// A volume `ng-volume` has mounted. The only one gVisor's kernel opens itself, with the
    /// range's users mapped, so the numbers on the disk are the image's own.
    Volume { from: PathBuf, to: String, read_only: bool },
    /// A declared file, a secret's, or the instance's `/etc/hosts`, which every execution has. It
    /// belongs to a user of the range, and no one inside can write it.
    File { from: PathBuf, to: String },
    /// An empty folder in memory, counted in the instance's: a scratch folder, or `/tmp` where the
    /// image's is empty. It always has a size, since without one a full folder ends the instance.
    Memory { to: String, most: u64, owner: User, mode: u16 },
}

/// An execution whose supervisor runs.
#[derive(Clone, Debug)]
pub struct Started {
    /// The supervisor's process.
    pub supervisor: u32,
    /// Its cgroup, whose files say its memory and its end.
    pub cgroup: PathBuf,
}

/// How an execution ended, as its supervisor wrote it down.
#[derive(Clone, Debug)]
pub struct EndRecord {
    pub exit: Exit,
    /// By the node's clock, in milliseconds since 1970, UTC.
    pub ended_at_ms: i64,
    pub ran: Duration,
    pub out_of_memory: bool,
    pub memory_peak: u64,
    /// At most 4 KiB.
    pub last_output: Vec<u8>,
    /// How many ends of this instance just before this one were removed unsent, to keep the
    /// newest 20.
    pub not_kept: u32,
}

/// An execution this machine has a record of, whoever started it.
#[derive(Clone, Debug)]
pub struct Found {
    pub id: ExecId,
    pub instance: Id,
    pub generation: u64,
    /// No other instance may get this range while this is found.
    pub range: UserRange,
    /// None: it has ended, and [`ended`] says how.
    pub running: Option<Started>,
}

/// Starts it, or finds it started.
pub fn start(_execution: &Execution, _dirs: &Dirs) -> Result<Started, Fault> {
    Err(Fault::not_built())
}

/// Asks it to end, and ends it when `grace` has passed. Returns when nothing of it runs.
pub fn stop(_id: ExecId, _grace: Duration, _dirs: &Dirs) -> Result<(), Fault> {
    Err(Fault::not_built())
}

/// How it ended. None: it runs.
pub fn ended(_id: ExecId, _dirs: &Dirs) -> Result<Option<EndRecord>, Fault> {
    Err(Fault::not_built())
}

/// Deletes the record of an execution, once `ng_nodeproto::v1::record_may_go` says so. Its output
/// stays: a node keeps that of an instance's last three ended generations (ADR 0028), and `start`
/// deletes what is older.
pub fn forget(_id: ExecId, _dirs: &Dirs) -> Result<(), Fault> {
    Err(Fault::not_built())
}

/// Every execution of this machine: what an agent that starts goes on from.
pub fn found(_dirs: &Dirs) -> Result<Vec<Found>, Fault> {
    Err(Fault::not_built())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ranges_do_not_meet() {
        let (a, b) = (UserRange::at(0).expect("the first"), UserRange::at(1).expect("the second"));
        assert_eq!(a.start() + UserRange::SIZE, b.start());
        let last = (0..).take_while(|n| UserRange::at(*n).is_some()).last().expect("some");
        assert!(UserRange::at(last).expect("the last").start() + UserRange::SIZE <= i32::MAX.cast_unsigned());
        assert!(last > 10_000, "{last}");
        assert!(UserRange::at(u32::MAX).is_none());
    }
}
