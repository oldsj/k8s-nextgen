//! Programs of ours that hold no privilege, `ng-fetch` and `ng-edge`, as the agent starts them: a
//! user of the program's own, one folder to stand in, a cgroup with its limits, nothing of the
//! agent's environment, and no way to gain anything.
//!
//! The agent starts itself with [`WORD`] first; that process gives up what it has and becomes the
//! program. The program's folder may lie below one that only root enters: it stands in it, and can
//! reach what is above by no name.
//!
//! `restic` is not ours and may read any file, so it gets less to see: a root of its own (`shut.rs`).

mod shut;

pub use shut::{READS, Shut, WRITES, files};

use crate::wake::Waker;
use ng_nodeproto::frame::{Decoder, Frame, MAX_FRAME, encode};
use ng_sandbox::{Cpu, Dirs, group};
use rustix::event::PollFlags;
use rustix::fs::{Mode, OFlags, open, openat};
use rustix::io::Errno;
use rustix::mount::{MountFlags, UnmountFlags, mount, mount_bind, mount_remount, unmount};
use rustix::net::{SendAncillaryBuffer, SendAncillaryMessage, SendFlags, sendmsg};
use rustix::process::{Gid, Resource, Rlimit, Uid, setrlimit, setsid, umask};
use rustix::thread::{
    CapabilitySet, remove_capability_from_bounding_set, set_no_new_privs, set_thread_groups, set_thread_res_gid, set_thread_res_uid,
};
use std::convert::Infallible;
use std::ffi::OsString;
use std::fs::{self, File};
use std::io::{ErrorKind, IoSlice, Read, Write};
use std::mem::MaybeUninit;
use std::num::NonZeroU32;
use std::os::fd::{AsFd, AsRawFd, BorrowedFd};
use std::os::unix::ffi::OsStringExt;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, chown, lchown};
use std::os::unix::net::{UnixListener, UnixStream};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

/// The first argument of an agent that is to become another program.
pub const WORD: &str = "confined";

/// The numbers of these programs' users, just below those of the instances. They have no name on the
/// node, so nothing has to be made for them, and no file of the node is theirs.
const USERS: u32 = ng_sandbox::UserRange::FIRST - 100;

/// The user of the gateway.
pub const EDGE: u32 = USERS;

/// The user of the fetcher at this place: no two run as one, so none can reach another's files.
pub const fn fetcher(slot: u32) -> u32 {
    USERS + 1 + slot
}

/// The user of the resolver.
pub const RESOLVER: u32 = USERS + 50;

/// The user of the relay.
pub const RELAY: u32 = USERS + 51;

/// The user of `restic`.
pub const RESTIC: u32 = USERS + 52;

/// How one is held.
pub struct Confined<'a> {
    /// Its cgroup's name. It is made new here: whoever starts it ended the one before.
    pub group: &'a str,
    pub user: u32,
    pub folder: &'a Path,
    pub memory: u64,
    pub processes: u32,
    pub weight: NonZeroU32,
    /// Files it may hold open.
    pub files: u32,
    /// Whether the kernel ends it before anything else when the node has no memory left.
    pub ends_first: bool,
    pub network: bool,
    /// With the node's folders: it can write in its own folder and nowhere else, `/tmp` and shared
    /// memory included, and sees none of what is mounted below them.
    pub apart: Option<&'a Dirs>,
    /// It runs for as long as the node does. If it is apart, what the machine unmounts goes from it too:
    /// a disk that it held on to could be taken out with something not written. So does it see what is
    /// mounted after its start, as any other user does. Of `/run`, where the machine's programs have
    /// their sockets, it sees its own folder and nothing else.
    pub stays: bool,
}

/// Where the machine's programs have their sockets. No mount that is read-only keeps one from connecting.
const SOCKETS: &str = "/run";
/// Our socket for a program that stays, in that program's folder.
const SOCKET: &str = "agent.sock";

/// A program of ours that runs for as long as the node has a use for it, and dials [`SOCKET`]. All of
/// them are [`Confined::apart`].
pub struct Program {
    /// As the log calls it.
    pub name: &'static str,
    /// Its cgroup, and its folder in the node's run folder.
    pub group: &'static str,
    pub user: u32,
    /// Which of the programs in `ng-edge` it is.
    pub role: &'static str,
    pub memory: u64,
    pub processes: u32,
    pub weight: NonZeroU32,
    pub files: u32,
    /// The pause before it starts again when it ends. It doubles up to [`AGAIN_LAST`] while the
    /// program does not dial.
    pub again_first: Duration,
}

const AGAIN_LAST: Duration = Duration::from_secs(30);
/// The program reads as it runs, so a write that waits longer has met one that does not.
const WRITE_WITHIN: Duration = Duration::from_secs(5);

struct Link {
    stream: UnixStream,
    decoder: Decoder,
}

/// What came of the program.
pub enum Came {
    /// It dialed, and knows nothing of what was said on an earlier connection.
    Connected,
    /// One message, still to be read.
    Said(Vec<u8>),
}

/// Keeps a [`Program`] running. The program outlives the agent, and one that an earlier agent started
/// goes on: it dials the same socket again.
pub struct Keeper {
    program: Program,
    dirs: Dirs,
    listener: Option<UnixListener>,
    /// The program, if this agent started it.
    child: Option<Child>,
    link: Option<Link>,
    start_at: Instant,
    pause: Duration,
}

impl Keeper {
    pub fn new(program: Program, dirs: Dirs) -> Keeper {
        let pause = program.again_first;
        Keeper { program, dirs, listener: None, child: None, link: None, start_at: Instant::now(), pause }
    }

    fn folder(&self) -> PathBuf {
        self.dirs.run.join(self.program.group)
    }

    /// Sees to it that it runs, or that it is started once its pause is over.
    pub fn run(&mut self) -> Result<(), String> {
        let (group, user) = (self.program.group, self.program.user);
        if self.listener.is_none() {
            // One that an earlier agent started dials the same path in the same folder, so the folder
            // stays as it is.
            let at = self.folder();
            // One of another bundle may speak with its agent in another way, and its folder goes.
            let own = fs::canonicalize(self.dirs.programs.join("ng-edge")).unwrap_or_default();
            if !group::is_populated(group) || !at.exists() || group::programs(group).iter().any(|p| *p != own) {
                group::end(group).map_err(|e| format!("ending an earlier one: {e}"))?;
                folder(&at, user).map_err(|e| format!("its folder: {e}"))?;
            }
            let path = at.join(SOCKET);
            let _ = fs::remove_file(&path);
            let listener = UnixListener::bind(&path).map_err(|e| format!("its socket: {e}"))?;
            lchown(&path, Some(user), Some(user)).map_err(|e| format!("its socket's owner: {e}"))?;
            self.listener = Some(listener);
        }
        if let Some(child) = &mut self.child
            && let Ok(Some(status)) = child.try_wait()
        {
            self.child = None;
            self.hang_up();
            self.start_at = Instant::now() + self.pause;
            eprintln!("ng-agent: {} ended: {status}; it starts again in {} ms", self.program.name, self.pause.as_millis());
            self.pause = (self.pause * 2).min(AGAIN_LAST);
        }
        if self.link.is_none() && self.start_at <= Instant::now() && !group::is_populated(group) {
            self.start().map_err(|e| format!("starting it: {e}"))?;
        }
        Ok(())
    }

    fn start(&mut self) -> std::io::Result<()> {
        group::end(self.program.group)?;
        let at = self.folder();
        let how = Confined {
            group: self.program.group,
            user: self.program.user,
            folder: &at,
            memory: self.program.memory,
            processes: self.program.processes,
            weight: self.program.weight,
            files: self.program.files,
            ends_first: false,
            network: true,
            apart: Some(&self.dirs),
            stays: true,
        };
        // It stands in its folder, and can enter none above.
        let mut command = how.command(&self.dirs.programs, "ng-edge", &[self.program.role, "--socket", SOCKET])?;
        self.child = Some(command.stdin(Stdio::null()).stdout(Stdio::null()).spawn()?);
        Ok(())
    }

    pub fn is_connected(&self) -> bool {
        self.link.is_some()
    }

    /// The pause before the next start, if the program ended now.
    pub fn pause(&self) -> Duration {
        self.pause
    }

    /// Waits for the program, for `other`, to be woken, or until a time. Whether `other` can be read,
    /// and what came of the program.
    pub fn wait(&mut self, waker: &Waker, other: Option<&dyn AsFd>, until: Option<Instant>) -> Result<(bool, Option<Came>), String> {
        let mut fds: Vec<(&dyn AsFd, PollFlags)> = other.map(|o| (o, PollFlags::IN)).into_iter().collect();
        fds.extend(self.listener.iter().map(|l| (l as &dyn AsFd, PollFlags::IN)));
        fds.extend(self.link.iter().map(|l| (&l.stream as &dyn AsFd, PollFlags::IN)));
        let mut ready = waker.wait(&fds, until)?.into_iter().map(|f| !f.is_empty());
        let is_other = other.is_some() && ready.next() == Some(true);
        let dialed = self.listener.is_some() && ready.next() == Some(true);
        let said = self.link.is_some() && ready.next() == Some(true);

        let came = if dialed {
            self.accept()?;
            Some(Came::Connected)
        } else if said {
            self.hear().unwrap_or_else(|e| {
                self.cut(&e);
                None
            })
        } else {
            None
        };
        Ok((is_other, came))
    }

    fn accept(&mut self) -> Result<(), String> {
        let Some(listener) = &self.listener else { return Ok(()) };
        let (stream, _) = listener.accept().map_err(|e| format!("its connection: {e}"))?;
        stream.set_write_timeout(Some(WRITE_WITHIN)).and_then(|()| stream.set_read_timeout(Some(WRITE_WITHIN))).map_err(|e| e.to_string())?;
        self.link = Some(Link { stream, decoder: Decoder::new(MAX_FRAME) });
        self.pause = self.program.again_first;
        Ok(())
    }

    fn hear(&mut self) -> Result<Option<Came>, String> {
        let Some(link) = &mut self.link else { return Ok(None) };
        match link.stream.read(link.decoder.space()).map_err(|e| e.to_string())? {
            0 => Err("it closed the connection".to_owned()),
            read => Ok(link.decoder.filled(read).map_err(|e| e.to_string())?.map(Came::Said)),
        }
    }

    /// Sends one message, with two descriptors at most. To one that is not connected, nothing.
    pub fn send(&mut self, message: &impl Frame, fds: &[BorrowedFd<'_>]) -> std::io::Result<()> {
        let Some(link) = &mut self.link else { return Ok(()) };
        let frame = encode(message).map_err(std::io::Error::other)?;
        let mut sent = 0;
        if !fds.is_empty() {
            let mut room = [MaybeUninit::uninit(); rustix::cmsg_space!(ScmRights(2))];
            let mut control = SendAncillaryBuffer::new(&mut room);
            if !control.push(SendAncillaryMessage::ScmRights(fds)) {
                return Err(std::io::Error::other("no room for its sockets"));
            }
            sent = sendmsg(&link.stream, &[IoSlice::new(&frame)], &mut control, SendFlags::NOSIGNAL)?;
        }
        link.stream.write_all(&frame[sent..])
    }

    /// Ends a connection, and says why. The program dials again.
    pub fn cut(&mut self, why: &dyn std::fmt::Display) {
        eprintln!("ng-agent: the connection of {}: {why}", self.program.name);
        self.link = None;
    }

    pub fn hang_up(&mut self) {
        self.link = None;
    }

    /// The node has no use for it: it runs no more, and its folder is gone.
    pub fn end(&mut self) -> Result<(), String> {
        let words = |e: std::io::Error| format!("ending it: {e}");
        self.hang_up();
        self.listener = None;
        group::end(self.program.group).map_err(words)?;
        if let Some(mut child) = self.child.take() {
            child.wait().map_err(words)?;
        }
        remove(&self.folder()).map_err(words)
    }
}

/// Removes a folder that such a program could write in, if it is there. `fs::remove_dir_all` holds a
/// descriptor for each level, so a tree some thousand folders deep would stop it, and with it whoever
/// waits. Here every folder first moves up to the top, so that two are open at most.
pub fn remove(at: &Path) -> std::io::Result<()> {
    let mut number = 0_u64;
    let mut goes = || -> std::io::Result<()> {
        for entry in fs::read_dir(at)? {
            let (path, is) = entry.and_then(|e| Ok((e.path(), e.file_type()?)))?;
            if !is.is_dir() {
                fs::remove_file(&path)?;
                continue;
            }
            for entry in fs::read_dir(&path)? {
                let (below, is) = entry.and_then(|e| Ok((e.path(), e.file_type()?)))?;
                if !is.is_dir() {
                    fs::remove_file(&below)?;
                    continue;
                }
                let mut up = at.join(number.to_string());
                while fs::symlink_metadata(&up).is_ok() {
                    number += 1;
                    up = at.join(number.to_string());
                }
                fs::rename(&below, &up)?;
            }
            fs::remove_dir(&path)?;
        }
        fs::remove_dir(at)
    };
    loop {
        match goes() {
            // A folder that changes while it is read may keep some of its names to itself.
            Err(e) if e.kind() == ErrorKind::DirectoryNotEmpty => {}
            Err(e) if e.kind() == ErrorKind::NotFound && !at.exists() => return Ok(()),
            done => return done,
        }
    }
}

/// A new folder of that user's, where there was one or not.
pub fn folder(at: &Path, user: u32) -> std::io::Result<()> {
    remove(at)?;
    fs::DirBuilder::new().mode(0o700).create(at)?;
    chown(at, Some(user), Some(user))
}

impl Confined<'_> {
    /// The command that becomes `program`, one of the bundle's.
    pub fn command(&self, programs: &Path, program: &str, args: &[&str]) -> std::io::Result<Command> {
        group::make(self.group, self.memory, self.processes, Cpu { weight: self.weight, most: None })?;
        let me = std::env::current_exe()?;
        let own: Vec<&str> = [("--net", !self.network), ("--mount", self.apart.is_some()), ("--ipc", self.apart.is_some())]
            .into_iter()
            .filter_map(|(namespace, its_own)| its_own.then_some(namespace))
            .collect();
        let mut c = if own.is_empty() {
            Command::new(me)
        } else {
            let mut c = Command::new("unshare");
            c.args(own).args(["--propagation", if self.stays { "slave" } else { "private" }]).arg("--").arg(me);
            c
        };
        let made = fs::metadata(group::path(self.group))?.ino();
        c.arg(WORD).arg(group::path(self.group)).arg(made.to_string()).arg(self.user.to_string()).arg(self.files.to_string());
        c.arg(if self.ends_first { "1000" } else { "0" }).arg(if self.stays { "stays" } else { "ends" });
        let none = Path::new("");
        c.args(self.apart.map_or([none, none], |d| [d.state.as_path(), d.run.as_path()])).arg(self.folder);
        c.arg(programs.join(program)).args(args);
        // The bundle's programs before the system's: of `mkfs.erofs` the system's is too old.
        c.env_clear().env("PATH", format!("{}:/usr/sbin:/usr/bin:/sbin:/bin", programs.display()));
        Ok(c)
    }
}

/// A mount of this process's namespace.
struct Mounted {
    at: PathBuf,
    flags: MountFlags,
    kind: Vec<u8>,
}

/// The mounts of `/proc/self/mountinfo`, those below others after them.
fn mounts(table: &[u8]) -> Option<Vec<Mounted>> {
    let one = |line: &[u8]| {
        let words: Vec<&[u8]> = line.split(|b| *b == b' ').collect();
        let kind = words.iter().position(|w| *w == b"-")? + 1;
        let flag = |name: &&[u8]| match *name {
            b"nosuid" => MountFlags::NOSUID,
            b"nodev" => MountFlags::NODEV,
            b"noexec" => MountFlags::NOEXEC,
            // The kernel keeps the rest as they are.
            _ => MountFlags::empty(),
        };
        let flags = words.get(5)?.split(|b| *b == b',').map(|w| flag(&w)).collect();
        // A space, a tab, a line's end and a backslash are written as three octal digits.
        let (mut at, mut left) = (Vec::new(), *words.get(4)?);
        while let Some((first, rest)) = left.split_first() {
            let digits = (*first == b'\\').then(|| rest.get(..3)).flatten();
            let byte = digits.and_then(|d| u8::from_str_radix(std::str::from_utf8(d).ok()?, 8).ok());
            at.push(byte.unwrap_or(*first));
            left = if byte.is_some() { &rest[3..] } else { rest };
        }
        Some(Mounted { at: PathBuf::from(OsString::from_vec(at)), flags, kind: words.get(kind)?.to_vec() })
    };
    table.split(|b| *b == b'\n').filter(|l| !l.is_empty()).map(one).collect()
}

/// Makes everything read-only for this process, whose mounts are its own, but its folder. What is
/// mounted below the node's folders, and every network namespace, goes: a mount that is held here
/// would outlive the instance it is of.
fn read_only_but(folder: &Path, of_the_node: [&Path; 2]) -> Result<(), String> {
    let whole = |path: &Path| fs::canonicalize(path).map_err(|e| format!("{}: {e}", path.display()));
    let folder = whole(folder)?;
    let [state, run] = of_the_node.map(whole);
    let (state, run) = (state?, run?);
    let table = fs::read("/proc/self/mountinfo").map_err(|e| format!("its mounts: {e}"))?;
    let all = mounts(&table).ok_or("its mounts cannot be read")?;
    mount_bind(&folder, &folder).map_err(|e| format!("its folder: {e}"))?;
    for m in all.iter().rev() {
        let below = |of: &Path| m.at != *of && m.at.starts_with(of);
        let goes = m.kind == b"nsfs" || (below(&state) || below(&run)) && !folder.starts_with(&m.at);
        let done = if goes {
            unmount(&m.at, UnmountFlags::DETACH)
        } else if m.kind == b"autofs" {
            // To go there would mount something. Only root writes in one.
            continue;
        } else {
            mount_remount(&m.at, MountFlags::BIND | MountFlags::RDONLY | m.flags, "")
        };
        match done {
            // Not there any more, or beneath another mount, where nothing reaches it.
            Ok(()) | Err(Errno::INVAL | Errno::NOENT | Errno::NOTDIR) => {}
            Err(e) => return Err(format!("the mount {}: {e}", m.at.display())),
        }
    }
    Ok(())
}

/// Puts an empty folder over [`SOCKETS`], with the program's own folder in it if that is there. The rest
/// is out of its sight, and so is what is mounted there later.
fn cover_sockets(folder: &Path) -> Result<(), String> {
    let words = |what: &'static str| move |e: Errno| format!("{what}: {e}");
    let folder = fs::canonicalize(folder).map_err(|e| format!("its folder: {e}"))?;
    let own = open(&folder, OFlags::PATH | OFlags::DIRECTORY | OFlags::CLOEXEC, Mode::empty()).map_err(words("its folder"))?;
    let flags = MountFlags::NOSUID | MountFlags::NODEV | MountFlags::NOEXEC;
    mount("nextgen", SOCKETS, "tmpfs", flags, c"mode=0700,size=64k").map_err(words("covering /run"))?;
    if folder.starts_with(SOCKETS) {
        fs::create_dir_all(&folder).map_err(|e| format!("its folder in the new /run: {e}"))?;
        mount_bind(format!("/proc/self/fd/{}", own.as_raw_fd()), &folder).map_err(words("its folder in the new /run"))?;
    }
    mount_remount(SOCKETS, MountFlags::BIND | MountFlags::RDONLY | flags, "").map_err(words("the new /run"))
}

/// Puts this process into the cgroup it was started for and no later one of the same name. An agent that
/// starts removes that cgroup, so a process that one before had just started ends here.
fn join(group: &OsString, made: &OsString) -> Result<(), String> {
    let cgroup = |e: std::io::Error| format!("its cgroup: {e}");
    let group = File::open(group).map_err(cgroup)?;
    if made.to_str() != Some(&group.metadata().map_err(cgroup)?.ino().to_string()) {
        return Err("its cgroup is gone".to_owned());
    }
    let within = openat(&group, "cgroup.procs", OFlags::WRONLY | OFlags::CLOEXEC, Mode::empty()).map_err(|e| cgroup(e.into()))?;
    File::from(within).write_all(b"0").map_err(cgroup)
}

fn number(text: &OsString) -> Result<u32, String> {
    text.to_str().and_then(|t| t.parse().ok()).ok_or_else(|| format!("{text:?} is no number"))
}

/// Bounds this process and all that come from it: how many files each may hold open, no core files, and
/// no capability but these.
fn bound(files: u32, but: CapabilitySet) -> Result<(), String> {
    let not = |what: &'static str| move |e: Errno| format!("{what}: {e}");
    umask(Mode::from_raw_mode(0o077));
    setrlimit(Resource::Nofile, Rlimit { current: Some(files.into()), maximum: Some(files.into()) }).map_err(not("its open files"))?;
    // At one byte the kernel starts no program for a core either.
    setrlimit(Resource::Core, Rlimit { current: Some(1), maximum: Some(1) }).map_err(not("its core files"))?;
    for capability in (CapabilitySet::all() - but).iter() {
        match remove_capability_from_bounding_set(capability) {
            // This kernel has no such capability.
            Ok(()) | Err(Errno::INVAL) => {}
            Err(e) => return Err(format!("the bounding set: {e}")),
        }
    }
    Ok(())
}

/// From root to another user, every capability goes with it.
fn become_user(user: u32) -> Result<(), String> {
    let not = |what: &'static str| move |e: Errno| format!("{what}: {e}");
    let (uid, gid) = (Uid::from_raw(user), Gid::from_raw(user));
    set_thread_groups(&[]).map_err(not("its groups"))?;
    set_thread_res_gid(gid, gid, gid).map_err(not("its group"))?;
    set_thread_res_uid(uid, uid, uid).map_err(not("its user"))
}

/// What the new process does, with the arguments after [`WORD`]. It returns only when it could not.
pub fn enter(args: impl Iterator<Item = OsString>) -> Result<Infallible, String> {
    let args: Vec<OsString> = args.collect();
    if let [first, rest @ ..] = args.as_slice()
        && first == shut::WORD
    {
        return shut::enter(rest);
    }
    let [group, made, user, files, score, stays, state, run, folder, program, args @ ..] = args.as_slice() else {
        return Err("confined GROUP NUMBER USER FILES SCORE STAYS STATE RUN FOLDER PROGRAM ARGUMENT...".to_owned());
    };
    let (user, files) = (number(user)?, number(files)?);
    let not = |what: &'static str| move |e: Errno| format!("{what}: {e}");
    join(group, made)?;
    fs::write("/proc/self/oom_score_adj", score.as_encoded_bytes()).map_err(|e| format!("its place when memory runs out: {e}"))?;
    // Nothing that ends the agent's session ends it.
    setsid().map_err(not("a session of its own"))?;
    if !state.is_empty() {
        read_only_but(Path::new(folder), [Path::new(state), Path::new(run)])?;
        if stays == "stays" {
            cover_sockets(Path::new(folder))?;
        }
    }
    std::env::set_current_dir(folder).map_err(|e| format!("its folder: {e}"))?;
    bound(files, CapabilitySet::empty())?;
    become_user(user)?;
    set_no_new_privs(true).map_err(not("giving up new privileges"))?;
    Err(format!("{}: {}", program.display(), Command::new(program).args(args).exec()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_mount_is_read_as_the_kernel_writes_it() {
        let table = b"30 1 0:27 / /run rw,nosuid,nodev,relatime shared:5 master:1 - tmpfs tmpfs rw\n\
            31 30 0:28 / /run/a\\040b\\134 ro,noexec - autofs none rw\n";
        let all = mounts(table).expect("a table");
        let seen: Vec<_> = all.iter().map(|m| (m.at.to_str().expect("text"), m.flags, m.kind.as_slice())).collect();
        assert_eq!(seen, [("/run", MountFlags::NOSUID | MountFlags::NODEV, &b"tmpfs"[..]), ("/run/a b\\", MountFlags::NOEXEC, b"autofs")]);
        assert!(mounts(b"30 1 0:27 / /run rw\n").is_none());
    }

    /// Names that the removal itself would give are there, and a link leads out.
    #[test]
    fn a_folder_goes_however_deep() {
        let at = std::env::temp_dir().join(format!("ng-remove-{}", std::process::id()));
        let kept = at.with_extension("kept");
        fs::create_dir_all(&kept).expect("a folder");
        for n in 0..3 {
            fs::create_dir_all(at.join(format!("{n}/1/0/2/x"))).expect("folders");
            fs::write(at.join(format!("{n}/1/file")), "").expect("a file");
            std::os::unix::fs::symlink(&kept, at.join(format!("{n}/1/0/link"))).expect("a link");
        }
        remove(&at).expect("removed");
        assert!(!at.exists() && kept.exists());
        remove(&at).expect("nothing to remove");
        fs::remove_dir(&kept).expect("removed");
    }
}
