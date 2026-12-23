//! The program `ng-super`: starts one execution, keeps its output and writes how it ended. It runs
//! as root, one an execution, outlives the agent, and reads nothing an instance wrote but its
//! output's bytes.
//!
//! ```text
//! ng-super FOLDER NAME RUNSC RUNSC-ROOT CGROUP OWN-CGROUP
//! ```
//!
//! FOLDER is the execution's, made by `ng-sandbox` with everything the start needs. What this
//! program puts there:
//!
//! - `lock`, held for as long as it lives: whoever can take it knows that no supervisor runs;
//! - `begun`, its process, written before `runsc` is started. An execution is started once: a
//!   second supervisor of one folder finds the lock held or `begun` there, and leaves;
//! - `started`, once `runsc` says that the application runs, and one byte on its standard output;
//! - `out-N`, the output, where N is the position of the file's first byte. The newest two are
//!   kept;
//! - `end`, synced: how it ended.
#![forbid(unsafe_code)]

use rustix::event::{PollFd, PollFlags, poll};
use rustix::fs::{FlockOperation, OFlags, fcntl_setfl, flock};
use rustix::io::Errno;
use rustix::pipe::{PipeFlags, pipe_with};
use rustix::process::{Pid, PidfdFlags, WaitOptions, WaitStatus, getpid, pidfd_open, set_child_subreaper, setsid, wait, waitpid};
use rustix::thread::set_thread_groups;
use std::fs::{self, File, OpenOptions};
use std::io::{self, ErrorKind, Read, Write};
use std::os::fd::OwnedFd;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode, Stdio};
use std::thread::sleep;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// The most bytes in one output file: with two of them kept, at most 1 MiB is.
const OUTPUT_FILE: u64 = 512 << 10;

struct Args {
    folder: PathBuf,
    name: String,
    runsc: PathBuf,
    runsc_root: PathBuf,
    /// The execution's cgroup, made with its limits.
    cgroup: PathBuf,
    /// This process's.
    own_cgroup: PathBuf,
}

fn args() -> Option<Args> {
    let mut a = std::env::args_os().skip(1);
    let mut path = || a.next().map(PathBuf::from);
    let (folder, name) = (path()?, path()?.to_str()?.to_owned());
    let parsed = Args { folder, name, runsc: path()?, runsc_root: path()?, cgroup: path()?, own_cgroup: path()? };
    path().is_none().then_some(parsed)
}

/// The output, in files of a bounded size named by the position of their first byte.
struct Output {
    folder: PathBuf,
    file: Option<File>,
    in_file: u64,
    position: u64,
    /// The file before this one.
    before: Option<PathBuf>,
}

impl Output {
    fn new(folder: &Path) -> Output {
        Output { folder: folder.to_owned(), file: None, in_file: 0, position: 0, before: None }
    }

    fn path(&self, first: u64) -> PathBuf {
        self.folder.join(format!("out-{first:020}"))
    }

    /// Keeps these bytes. A disk that takes none loses output and never ends an application.
    fn put(&mut self, bytes: &[u8]) {
        if self.file.is_none() || self.in_file >= OUTPUT_FILE {
            let old = self.file.is_some().then(|| self.path(self.position - self.in_file));
            if let Some(oldest) = std::mem::replace(&mut self.before, old) {
                let _ = fs::remove_file(oldest);
            }
            self.file = OpenOptions::new().append(true).create(true).open(self.path(self.position)).ok();
            self.in_file = 0;
        }
        if let Some(f) = &mut self.file {
            let _ = f.write_all(bytes);
        }
        self.in_file += bytes.len() as u64;
        self.position += bytes.len() as u64;
    }

    /// What the pipe holds now. False: every writer has closed it.
    fn drain(&mut self, pipe: &mut File) -> io::Result<bool> {
        let mut buf = [0; 16 << 10];
        loop {
            match pipe.read(&mut buf) {
                Ok(0) => return Ok(false),
                Ok(n) => self.put(&buf[..n]),
                Err(e) if e.kind() == ErrorKind::WouldBlock => return Ok(true),
                Err(e) if e.kind() == ErrorKind::Interrupted => {}
                Err(e) => return Err(e),
            }
        }
    }

    /// Keeps the output until this child has ended, and says how it did.
    fn until_ended(&mut self, pipe: &mut File, pid: Pid) -> io::Result<WaitStatus> {
        let process: OwnedFd = pidfd_open(pid, PidfdFlags::empty())?;
        let mut open = true;
        loop {
            let ended = {
                let mut fds = [PollFd::new(&process, PollFlags::IN), PollFd::new(pipe, PollFlags::IN)];
                // Once every writer has closed it, a pipe is always ready: it is asked no more.
                let watched = if open { &mut fds[..] } else { &mut fds[..1] };
                match poll(watched, None) {
                    Ok(_) | Err(Errno::INTR) => {}
                    Err(e) => return Err(e.into()),
                }
                !fds[0].revents().is_empty()
            };
            if open {
                open = self.drain(pipe)?;
            }
            if ended && let Some((_, status)) = waitpid(Some(pid), WaitOptions::empty())? {
                return Ok(status);
            }
        }
    }
}

fn write_synced(path: &Path, text: &str) -> io::Result<()> {
    let new = path.with_extension("new");
    let mut f = File::create(&new)?;
    f.write_all(text.as_bytes())?;
    f.sync_all()?;
    fs::rename(&new, path)?;
    path.parent().map_or(Ok(()), |folder| File::open(folder)?.sync_all())
}

/// A number from a cgroup's file: the whole file, or the line that starts with `key`.
fn figure(cgroup: &Path, file: &str, key: Option<&str>) -> u64 {
    let text = fs::read_to_string(cgroup.join(file)).unwrap_or_default();
    let of = |t: &str| t.trim().parse().ok();
    match key {
        None => of(&text),
        Some(k) => text.lines().find_map(|l| l.strip_prefix(k).and_then(|rest| rest.strip_prefix(' ')).and_then(of)),
    }
    .unwrap_or(0)
}

/// Ends whatever is left in the cgroup and removes it. The kernel kills all of it at once.
fn clear(cgroup: &Path) {
    let _ = fs::write(cgroup.join("cgroup.kill"), "1");
    // Every child but those that ended already: gVisor's helpers, whose parent this process is.
    while !matches!(wait(WaitOptions::empty()), Err(Errno::CHILD)) {}
    for _ in 0..100 {
        match fs::remove_dir(cgroup) {
            Err(e) if e.kind() == ErrorKind::ResourceBusy => sleep(Duration::from_millis(10)),
            Ok(()) | Err(_) => return,
        }
    }
}

fn supervise(a: &Args) -> io::Result<()> {
    // Before anything else is touched: a second supervisor must not change what the first has.
    let lock = File::open(a.folder.join("lock"))?;
    match flock(&lock, FlockOperation::NonBlockingLockExclusive) {
        Ok(()) => {}
        Err(Errno::WOULDBLOCK) => return Ok(()),
        Err(e) => return Err(e.into()),
    }
    match OpenOptions::new().write(true).create_new(true).open(a.folder.join("begun")) {
        Ok(mut f) => f.write_all(getpid().as_raw_nonzero().to_string().as_bytes())?,
        Err(e) if e.kind() == ErrorKind::AlreadyExists => return Ok(()),
        Err(e) => return Err(e),
    }

    // Out of the agent's session and cgroup, so that nothing that ends the agent ends this.
    let _ = setsid();
    fs::write(a.own_cgroup.join("cgroup.procs"), "0")?;
    // gVisor's processes keep their starter's additional groups and cannot drop them.
    set_thread_groups(&[])?;
    // The application's process and gVisor's helpers become this process's children.
    set_child_subreaper(Some(getpid()))?;

    let runsc = |args: &[&str]| {
        let mut c = Command::new(&a.runsc);
        // The one log of runsc that gVisor's processes keep open is on the execution's own
        // filesystem, like all else they can write.
        c.arg("--root").arg(&a.runsc_root).arg("--log").arg(a.folder.join("f/runsc.log")).args(args).stdin(Stdio::null());
        c
    };
    let (read, write) = pipe_with(PipeFlags::CLOEXEC)?;
    fcntl_setfl(&read, OFlags::NONBLOCK)?;
    let (mut pipe, mut output) = (File::from(read), Output::new(&a.folder));
    let pid_file = a.folder.join("pid");
    let since = Instant::now();
    let run = runsc(&["run", "--detach", "--bundle"])
        .arg(&a.folder)
        .arg("--pid-file")
        .arg(&pid_file)
        .arg(&a.name)
        .stdout(Stdio::from(write.try_clone()?))
        .stderr(Stdio::from(write))
        .spawn()?;
    let run = Pid::from_raw(run.id().cast_signed()).ok_or(ErrorKind::InvalidData)?;
    let started = output.until_ended(&mut pipe, run)?;

    let how = if started.exit_status() == Some(0) {
        let text = fs::read_to_string(&pid_file)?;
        let main = text.trim().parse().ok().and_then(Pid::from_raw).ok_or(ErrorKind::InvalidData)?;
        File::create(a.folder.join("started"))?;
        // Nobody may be there to read it: the agent can be gone.
        let _ = io::stdout().write_all(b"s").and_then(|()| io::stdout().flush());
        let status = output.until_ended(&mut pipe, main)?;
        match (status.exit_status(), status.terminating_signal()) {
            (Some(code), _) => format!("code {code}"),
            (None, Some(signal)) => format!("signal {signal}"),
            (None, None) => "lost 0".to_owned(),
        }
    } else {
        format!("start {}", started.exit_status().unwrap_or(-1))
    };

    let at = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis());
    let killed = figure(&a.cgroup, "memory.events", Some("oom_kill"));
    let peak = figure(&a.cgroup, "memory.peak", None);
    let ran = since.elapsed().as_millis();
    write_synced(&a.folder.join("end"), &format!("{how}\nat {at}\nran {ran}\nkilled {killed}\npeak {peak}\n"))?;

    // gVisor's own record of the container, then whatever is left of its processes.
    let _ = runsc(&["delete", "--force", &a.name]).stdout(Stdio::null()).stderr(Stdio::null()).status();
    clear(&a.cgroup);
    Ok(())
}

fn main() -> ExitCode {
    let Some(a) = args() else {
        eprintln!("usage: ng-super FOLDER NAME RUNSC RUNSC-ROOT CGROUP OWN-CGROUP");
        return ExitCode::from(2);
    };
    match supervise(&a) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            // `ng-sandbox` finds no `end` and no supervisor, ends what runs and says so.
            eprintln!("ng-super: {}: {e}", a.name);
            ExitCode::FAILURE
        }
    }
}
