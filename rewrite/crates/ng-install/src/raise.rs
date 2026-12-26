//! A raise takes this machine to a newer bundle, and puts back what was there when the new control
//! plane does not come up (ADR 0020).
//!
//! It is cut off anywhere and goes on by the same command: each step is in one file, on the disk
//! before anything of it is done, and `ngd` goes by the same file (`ng_model::raise`). A copy of the
//! store is good only for as long as nobody has had the store since it was made. So the store is held
//! from before the copy until the file says `started`, and from then on the earlier `ngd` does not
//! start. A raise that was cut off before that begins again with a new copy, since the machine may
//! have started the earlier one meanwhile.
//!
//! The `nextgen` that is installed checks the new bundle and puts it in its folders. All after that
//! is done by the new bundle's own.

use crate::bundle::{self, AGENT, Bundle, DRAIN, SERVER, home, kept_units, put_units};
use crate::copy::{self, Sums};
use crate::files::{self, BEFORE, BUNDLES, FREEZE, JUDGED, NODE, OF_NODE, OF_SERVER, PROGRAMS, RAISE, STATE, STORE, VALUES, link, put, run};
use crate::machine::{self, free};
use crate::{Missing, Said, Stopped, hex, last_said, step, within};
use ng_model::raise::{Bundle as Is, Raise as Open, Step};
use std::fs::{self, DirBuilder, File};
use std::io::ErrorKind;
use std::os::unix::fs::{DirBuilderExt, chown};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::thread::sleep;
use std::time::{Duration, Instant};

/// How long a control plane may take to come up. One that rebuilds a large store takes minutes.
const UP_WITHIN: Duration = Duration::from_secs(600);
/// So many ends of its own, and it does not come up.
const ENDS: u32 = 3;
const SAID_EACH: Duration = Duration::from_secs(10);
/// What the copy's sums are kept in, beside it, and room for the file of a raise that is led back on a
/// full disk.
const SUMS: &str = "sums.json";
const ROOM: &str = "room";

#[derive(Clone, Debug, Default)]
pub struct Raise {
    /// The unpacked bundle. None: the raise that is open goes on.
    pub folder: Option<PathBuf>,
    /// It goes back, while that can be.
    pub back: bool,
    /// It says what it would do.
    pub plan: bool,
    /// What is installed need not answer.
    pub mend: bool,
    /// The bundle need not be signed.
    pub unsigned: bool,
    /// What runs is not started again on another runtime.
    pub stay: bool,
}

/// What came of it.
#[derive(Clone, Debug)]
pub enum Raised {
    /// This program goes on with `raise --go-on` and the same flags: the new bundle's own.
    By(PathBuf),
    Done(String),
}

/// What is at the control plane's address.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Answer {
    Open,
    /// A control plane of this bundle, which waits for a raise.
    Closed(u32),
    None(String),
}

/// The way to the control plane of this machine, which the command line has.
pub trait Door {
    fn ask(&self) -> Answer;
    /// The names of what these identities are, for a person: as many as can be had.
    fn names(&self, of: Vec<String>) -> Vec<String>;
}

fn no(what: impl Into<String>, fix: impl Into<String>) -> Stopped {
    Stopped::Missing(vec![Missing { what: what.into(), fix: fix.into() }])
}

fn failed(step: &str, why: impl Into<String>) -> Stopped {
    Stopped::Failed { step: step.to_owned(), why: why.into(), again: true }
}

/// The raise that is open.
pub fn open() -> Result<Option<Open>, String> {
    match fs::read(RAISE) {
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
        Err(e) => Err(format!("{RAISE}: {e}")),
        Ok(text) => serde_json::from_slice(&text).map(Some).map_err(|e| format!("{RAISE}: {e}")),
    }
}

/// The same in words, for a person who may not be root.
pub fn raise_that_is_open() -> Option<String> {
    Some(match open() {
        Ok(None) => return None,
        Ok(Some(r)) => format!("the raise of this machine from bundle {} to {} is open: it stopped at the step {:?}, or runs now", r.from, r.to, r.step),
        Err(why) => format!("the raise of this machine that is open cannot be read: {why}"),
    })
}

fn delete(path: impl AsRef<Path>) -> Result<(), String> {
    let path = path.as_ref();
    let gone = if path.is_dir() { fs::remove_dir_all(path) } else { fs::remove_file(path) };
    match gone {
        Err(e) if e.kind() != ErrorKind::NotFound => Err(format!("{}: {e}", path.display())),
        Ok(()) | Err(_) => Ok(()),
    }
}

/// Ends a raise that led to nothing: its copies, its file, and what it brought. What is left of the last
/// when this is cut off, the next raise writes over.
fn forget(raise: &Open) -> Result<(), String> {
    close()?;
    delete(home(raise.to))?;
    // It was not there before, and no agent that would start anything in it ran.
    if raise.new_runtime && let Some(runtime) = raise.runtimes.last() {
        delete(Path::new(files::RUNTIMES).join(runtime))?;
    }
    Ok(())
}

/// From here on no raise is open.
fn close() -> Result<(), String> {
    [BEFORE, JUDGED, RAISE].into_iter().try_for_each(delete)?;
    File::open(STATE).and_then(|f| f.sync_all()).map_err(|e| format!("{STATE}: {e}"))
}

pub fn raise(ask: &Raise, door: &dyn Door, say: &mut dyn FnMut(Said)) -> Result<Raised, Stopped> {
    if !rustix::process::geteuid().is_root() {
        return Err(no("this was not started by root", "run it again with sudo"));
    }
    let Some(node) = bundle::of(OF_NODE) else {
        return Err(no("nothing is installed here that could be raised", "`nextgen install` makes a cluster on this machine, and `nextgen join` a node"));
    };
    // Until this process ends or becomes the next.
    let only = File::open(PROGRAMS).map_err(|e| failed("the raise", format!("{PROGRAMS}: {e}")))?;
    if only.try_lock().is_err() {
        return Err(no("another raise runs on this machine now", "wait for its end"));
    }
    let raise = open().map_err(|why| failed("the raise that is open", why))?;
    if let Some(folder) = &ask.folder {
        return begin(ask, folder, &node, raise, say);
    }
    let Some(raise) = raise else {
        return Err(no("no raise is open", "`nextgen raise FOLDER` begins one, with the folder of an unpacked bundle"));
    };
    let given_up = |to| Raised::Done(format!("the raise to bundle {to} is given up, and nothing was changed"));
    // Any `nextgen` can do this, and the new one may be there by half.
    if ask.back && raise.step == Step::Look {
        forget(&raise).map_err(|why| failed("the new bundle's folders", why))?;
        return Ok(given_up(raise.to));
    }
    let own = home(raise.to);
    let here = std::env::current_exe().ok().and_then(|p| p.parent().map(Path::to_owned));
    if here != own.canonicalize().ok() {
        // Read again: a raise that was cut off may have left half of it.
        let there = Bundle::open(&own).map_err(|mut wrong| {
            wrong.iter_mut().for_each(|m| m.fix = "`nextgen raise FOLDER` with the unpacked bundle puts it there again".to_owned());
            Stopped::Missing(wrong)
        })?;
        there.taken(raise.unsigned).map_err(Stopped::Missing)?;
        return Ok(Raised::By(own.join("nextgen")));
    }
    let raise = Open { mend: raise.mend || ask.mend, stay: raise.stay || ask.stay, ..raise };
    Run { raise, door, say, ask, why: None }.go()
}

/// Checks the new bundle and puts it in its folders. Nothing runs in them yet.
fn begin(ask: &Raise, folder: &Path, node: &Is, raise: Option<Open>, say: &mut dyn FnMut(Said)) -> Result<Raised, Stopped> {
    let bundle = Bundle::open(folder).map_err(Stopped::Missing)?;
    say(Said::Met(bundle.taken(ask.unsigned).map_err(Stopped::Missing)?));
    let to = bundle.is.bundle;
    let from = bundle::of(OF_SERVER).map_or(node.bundle, |server| server.bundle);
    let words = |e| failed("the new bundle's folders", e);
    match &raise {
        None => {}
        // Nothing but its folders was made, and they may be half made.
        Some(r) if r.step == Step::Look => {
            if r.to != to {
                forget(r).map_err(words)?;
            }
        }
        Some(r) if r.to == to => {
            if bundle.has_another_here() {
                return Err(no(format!("the raise that is open is to another bundle with the number {to}"), "give that one, or `nextgen raise --back`"));
            }
            bundle.put().map_err(words)?;
            return Ok(Raised::By(home(to).join("nextgen")));
        }
        // The control plane has gone over whole, and a node that could not may do so with a later one.
        Some(r) if r.step >= Step::Opened && r.to < to => delete(BEFORE).map_err(words)?,
        Some(r) => return Err(no(format!("the raise from bundle {} to {} is open", r.from, r.to), "`nextgen raise --go-on` ends it, and `nextgen raise --back` leads back while that can be")),
    }
    if to <= from.max(node.bundle) {
        return Err(no(format!("bundle {to} is not newer than {}, which is installed", from.max(node.bundle)), "give a bundle with a higher number: an earlier one may have a flaw that is known"));
    }
    let new = Open {
        id: hex(&ng_crypto::random::<16>().map_err(|e| failed("the raise", e.to_string()))?),
        from,
        node: node.bundle,
        to,
        step: Step::Look,
        new_runtime: !bundle.runtime().exists() || raise.is_some_and(|r| r.new_runtime && r.runtimes.last() == Some(&bundle.is.runtime)),
        // The agent removes a runtime that nothing runs in, unless it is named here.
        runtimes: vec![node.runtime.clone(), bundle.is.runtime.clone()],
        mend: ask.mend,
        unsigned: bundle.unsigned.is_some(),
        stay: ask.stay,
    };
    write(&new).and_then(|()| bundle.put()).map_err(words)?;
    Ok(Raised::By(home(to).join("nextgen")))
}

/// On the disk when this returns.
fn write(raise: &Open) -> Result<(), String> {
    put(RAISE, &serde_json::to_vec(raise).map_err(|e| e.to_string())?, 0o644, None)
}

/// The store, for as long as this is held: no `ngd` opens it.
fn hold() -> Result<File, String> {
    let store = File::open(STORE).map_err(|e| format!("{STORE}: {e}"))?;
    store.try_lock().map_err(|e| format!("a control plane has the store open that systemd did not start: {STORE}: {e}"))?;
    Ok(store)
}

/// Where the two trees of a control plane are, and their copies below a folder.
fn trees(below: &str) -> [(PathBuf, PathBuf); 2] {
    [(STORE, "store"), (VALUES, "store.secrets")].map(|(tree, name)| (tree.into(), Path::new(below).join(name)))
}

/// A folder that only this user enters, new.
fn new_folder(path: &Path, owner: (u32, u32)) -> Result<(), String> {
    delete(path)?;
    let made = DirBuilder::new().mode(0o700).create(path).and_then(|()| chown(path, Some(owner.0), Some(owner.1)));
    made.map_err(|e| format!("{}: {e}", path.display()))
}

/// The instances with a record here that runs in another runtime than this. A job ends by itself.
fn others(runtime: &str) -> Result<Vec<String>, String> {
    #[derive(serde::Deserialize)]
    struct Record {
        asked: Asked,
        runtime: PathBuf,
    }
    #[derive(serde::Deserialize)]
    struct Asked {
        id: String,
        lifecycle: String,
    }
    let all = Path::new(NODE).join("x");
    let mut found = Vec::new();
    for folder in fs::read_dir(&all).into_iter().flatten().flatten().map(|e| e.path()).filter(|f| !f.join("end").exists()) {
        // One that is being removed may be gone by now.
        let Ok(text) = fs::read(folder.join("record")) else { continue };
        let Record { asked, runtime: on } = serde_json::from_slice(&text).map_err(|e| format!("{}: {e}", folder.join("record").display()))?;
        if !on.ends_with(runtime) && asked.lifecycle != "Job" {
            found.push(asked.id);
        }
    }
    found.sort();
    Ok(found)
}

/// Of a unit that a person changed.
fn differs(unit: &str, bundle: u32) -> String {
    let own = home(bundle).join(Path::new(unit).file_name().unwrap_or_default());
    format!("{unit} is not as bundle {bundle} has it, and stays as it is; `diff {} {unit}` shows how", own.display())
}

struct Run<'a> {
    raise: Open,
    door: &'a dyn Door,
    say: &'a mut dyn FnMut(Said),
    ask: &'a Raise,
    /// Why it goes back, if this run knows.
    why: Option<String>,
}

impl Run<'_> {
    fn set(&mut self, to: Step) -> Result<(), String> {
        let next = Open { step: to, ..self.raise.clone() };
        write(&next)?;
        self.raise = next;
        Ok(())
    }

    fn step(&mut self, name: &str, work: impl FnOnce(&mut Self) -> Result<String, String>) -> Result<(), Stopped> {
        (self.say)(Said::Begins(name.to_owned()));
        let done = work(self).map_err(|why| failed(name, why))?;
        (self.say)(Said::Done(done));
        Ok(())
    }

    fn go(mut self) -> Result<Raised, Stopped> {
        let (from, to) = (self.raise.from, self.raise.to);
        if self.ask.back {
            match self.raise.step {
                Step::Stopped | Step::Copied | Step::Judged => {
                    self.give_up().map_err(|why| failed("the way back", why))?;
                    return Ok(Raised::Done(format!("the raise to bundle {to} is given up, and bundle {from} serves")));
                }
                Step::Started => self.lead_back()?,
                Step::Look | Step::Back | Step::Returned | Step::Opened | Step::Node | Step::Renewed => {}
            }
            if self.raise.step >= Step::Opened {
                return Err(no(format!("the control plane of bundle {to} has opened its door, and what it has taken since would be lost: there is no way back"), "`nextgen raise --go-on`"));
            }
        }
        loop {
            match self.raise.step {
                Step::Look => {
                    if let Err(e) = self.look() {
                        forget(&self.raise).map_err(|why| failed("the new bundle's folders", why))?;
                        return Err(e);
                    }
                    if self.ask.plan {
                        forget(&self.raise).map_err(|why| failed("the new bundle's folders", why))?;
                        return Ok(Raised::Done("nothing was changed".to_owned()));
                    }
                    let first = if Path::new(OF_SERVER).exists() { Step::Stopped } else { Step::Node };
                    self.set(first).map_err(|why| failed("the raise", why))?;
                }
                // Whoever was cut off in one of them made a copy that may be old by now.
                Step::Stopped | Step::Copied | Step::Judged => {
                    if let Err(e) = self.copy() {
                        let after = self.give_up().err().map(|why| format!("\nThe way back stopped too: {why}")).unwrap_or_else(|| format!("\nNothing was changed, and bundle {from} serves"));
                        return Err(match e {
                            Stopped::Failed { step, why, .. } => Stopped::Failed { step, why: why + &after, again: false },
                            Stopped::Missing(_) => e,
                        });
                    }
                }
                Step::Started => {
                    if let Err(e) = self.start() {
                        self.why = Some(match e {
                            Stopped::Failed { why, .. } => why,
                            Stopped::Missing(_) => String::new(),
                        });
                        self.lead_back()?;
                    }
                }
                Step::Back => self.put_back()?,
                Step::Returned => return self.returned(),
                Step::Opened => self.opened()?,
                Step::Node => self.node()?,
                Step::Renewed => return self.done(),
            }
        }
    }

    // ---- Before anything is changed. ----

    fn look(&mut self) -> Result<(), Stopped> {
        let (from, to) = (self.raise.from, self.raise.to);
        let words = |e| failed("the plan", e);
        let is = |n: u32| bundle::of(home(n)).ok_or_else(|| failed("the plan", format!("{} says of no bundle", home(n).display())));
        let (old, new) = (is(from)?, is(to)?);
        let mut missing = Vec::new();
        let mut need = |what: String, fix: &str| missing.push(Missing { what, fix: fix.to_owned() });
        if new.release < old.release || new.release > old.release + 1 {
            need(format!("bundle {to} is of release {}, and this machine is at release {}", new.release, old.release), "raise it to a bundle of each release in turn");
        }
        let server = Path::new(OF_SERVER).exists();
        const MEND: &str = "if this bundle is to mend that, the same command with --mend goes on";
        if server && !self.raise.mend {
            match self.door.ask() {
                Answer::Open => {}
                Answer::Closed(n) => need(format!("the control plane of bundle {n} waits for a raise that is not here"), "wait ten minutes, and it opens"),
                Answer::None(why) => need(format!("the control plane that is installed does not answer: {why}"), MEND),
            }
        }
        let is_node = machine::joined().is_some_and(|j| j.is_node());
        // One that lost its control plane, as in a raise that was led back just now, tries again within 15 s.
        let until = Instant::now() + Duration::from_secs(20);
        while is_node && !self.raise.mend && !machine::in_session() && Instant::now() < until {
            sleep(Duration::from_millis(200));
        }
        if is_node && !self.raise.mend && !machine::in_session() {
            need("this machine's agent has no session with the control plane".to_owned(), MEND);
        }
        let mut copies = 0;
        if server {
            let store = copy::size(Path::new(STORE)).map_err(words)?;
            let values = if Path::new(VALUES).exists() { copy::size(Path::new(VALUES)).map_err(words)? } else { 0 };
            // The copy, the one that is judged, what it is rebuilt to, and the same at the new start.
            copies = 4 * store + values + (64 << 20);
            for (at, bytes) in [(STATE, copies), ("/tmp", store + (64 << 20))] {
                if free(Path::new(at)) < bytes {
                    need(format!("{at} has {} MiB free, and copies of the store need {}", free(Path::new(at)) >> 20, bytes >> 20), "free room there");
                }
            }
        }
        if !missing.is_empty() {
            return Err(Stopped::Missing(missing));
        }
        let mut plan = vec![format!("from bundle {from}, release {}, to bundle {to}, release {}", old.release, new.release)];
        if server {
            plan.push(format!("the API is away while the store is copied, {} MiB in all, and the new control plane starts. What runs goes on", copies >> 20));
            if new.release != old.release {
                match self.brings(Path::new(STORE)) {
                    Ok(lines) if lines.is_empty() => plan.push("the store takes the new release's number, and nothing else changes in it".to_owned()),
                    Ok(lines) => plan.extend(lines.into_iter().map(|l| format!("the store: {l}"))),
                    // It is read while it is written, so it may have changed in between.
                    Err(_) => plan.push("what changes in the store is said once the control plane has stopped, before anything is changed".to_owned()),
                }
            }
        }
        let changed = if server { &[SERVER, DRAIN, AGENT][..] } else { &[DRAIN, AGENT] };
        plan.extend(kept_units(changed, to, Some(from)).map_err(words)?.into_iter().map(|unit| differs(&unit, from)));
        let others = others(&new.runtime).map_err(words)?;
        plan.push(match others.len() {
            0 => "no instance is started again".to_owned(),
            n if self.raise.stay => format!("{n} instances stay on another gVisor than this bundle's, each until it is started again for another reason"),
            _ => format!("this node's agent starts these again, one after the other, each within its time to stop, for this bundle's gVisor: {}", self.door.names(others).join(", ")),
        });
        plan.into_iter().for_each(|line| (self.say)(Said::Met(line)));
        Ok(())
    }

    /// What the new control plane would bring to the store in this folder. It runs as its own user, and
    /// writes in a folder of its own.
    fn brings(&self, store: &Path) -> Result<Vec<String>, String> {
        let (uid, gid) = files::user().ok_or("the control plane's user is gone")?;
        let scratch = Path::new(JUDGED).join("tmp");
        if !store.starts_with(JUDGED) {
            new_folder(Path::new(JUDGED), (uid, gid))?;
        }
        new_folder(&scratch, (uid, gid))?;
        let mut judge = Command::new(home(self.raise.to).join("ngd"));
        judge.arg("judge").arg(store).env_clear().env("TMPDIR", &scratch).current_dir("/").uid(uid).gid(gid);
        let out = judge.output().map_err(|e| format!("ngd judge: {e}"));
        delete(JUDGED)?;
        let out = out?;
        let lines = |bytes: &[u8]| String::from_utf8_lossy(bytes).trim().to_owned();
        if out.status.success() { Ok(lines(&out.stdout).lines().map(str::to_owned).collect()) } else { Err(lines(&out.stderr)) }
    }

    // ---- With the control plane stopped, and all as it was. ----

    fn copy(&mut self) -> Result<(), Stopped> {
        self.step("the control plane stops", |run| {
            run.set(Step::Stopped)?;
            run.stop_whole()
        })?;
        // Whoever starts the earlier one by hand now is told that the store is taken.
        let held = hold().map_err(|why| failed("the copy of the store", why))?;
        self.step("the copy of the store", |run| {
            run.set(Step::Copied)?;
            new_folder(Path::new(BEFORE), (0, 0))?;
            let mut all = Vec::<Sums>::new();
            for (tree, copy) in trees(BEFORE) {
                new_folder(&copy, (0, 0))?;
                all.push(if tree.exists() { copy::tree(&tree, &copy, None)? } else { Sums::new() });
            }
            put(Path::new(BEFORE).join(SUMS), &serde_json::to_vec(&all).map_err(|e| e.to_string())?, 0o600, None)?;
            put(Path::new(BEFORE).join(ROOM), &vec![1; 1 << 20], 0o600, None)?;
            Ok(format!("{} files, each read again", all.iter().map(Sums::len).sum::<usize>()))
        })?;
        self.step("the new control plane judges a copy", |run| {
            run.set(Step::Judged)?;
            let owner = files::user().ok_or("the control plane's user is gone")?;
            new_folder(Path::new(JUDGED), owner)?;
            let copy = Path::new(JUDGED).join("store");
            new_folder(&copy, owner)?;
            copy::tree(&Path::new(BEFORE).join("store"), &copy, Some(owner))?;
            let brings = run.brings(&copy)?;
            Ok(if brings.is_empty() { "it takes the store".to_owned() } else { format!("it brings: {}", brings.join("; ")) })
        })?;
        self.set(Step::Started).map_err(|why| failed("the new control plane", why))?;
        // The earlier one goes by the file from here on.
        drop(held);
        Ok(())
    }

    /// Stops the control plane so that it leaves its mark of a clean stop, which one that was killed
    /// before, or that is broken, has not left.
    fn stop_whole(&mut self) -> Result<String, String> {
        let whole = || Path::new(STORE).join("state.clean").exists();
        run("systemctl", &["stop", SERVER])?;
        if !whole() && !self.raise.mend {
            self.starts()?;
            self.up(|answer| *answer == Answer::Open)?;
            run("systemctl", &["stop", SERVER])?;
            if !whole() {
                return Err(format!("it does not stop as it should, and `journalctl -u {SERVER}` says why"));
            }
        }
        Ok(if whole() { "stopped" } else { "it left no mark of a clean stop, and the new one applies the log" }.to_owned())
    }

    /// Back to what serves, from any step before the new control plane may have had the store.
    fn give_up(&mut self) -> Result<(), String> {
        self.starts()?;
        if !self.raise.mend {
            self.up(|answer| *answer == Answer::Open)?;
        }
        forget(&self.raise)
    }

    // ---- The new control plane, and the way back from it. ----

    /// Starts the unit, once, with its earlier failures forgotten.
    fn starts(&self) -> Result<(), String> {
        run("systemctl", &["reset-failed", SERVER])?;
        run("systemctl", &["restart", SERVER]).map(|_| ())
    }

    /// Waits until what answers is what is asked for.
    fn up(&mut self, is_it: impl Fn(&Answer) -> bool) -> Result<(), String> {
        let began = Instant::now();
        let mut say_at = began + SAID_EACH;
        loop {
            let answer = self.door.ask();
            if is_it(&answer) {
                return Ok(());
            }
            let state = run("systemctl", &["show", "--property", "NRestarts,ActiveState", SERVER])?;
            let of = |name: &str| state.lines().find_map(|l| l.strip_prefix(name)?.strip_prefix('=')).unwrap_or_default().to_owned();
            let ends = of("NRestarts").parse::<u32>().unwrap_or(0);
            let why = match of("ActiveState").as_str() {
                _ if ends >= ENDS => format!("it ended {ends} times"),
                "failed" | "inactive" => "it ended, and its unit starts it no more".to_owned(),
                _ if began.elapsed() > UP_WITHIN => format!("after {} minutes it does not answer", UP_WITHIN.as_secs() / 60),
                _ => String::new(),
            };
            if !why.is_empty() {
                return Err(format!("{why}. It said last:\n{}", last_said(SERVER)));
            }
            if say_at <= Instant::now() {
                say_at += SAID_EACH;
                (self.say)(Said::Met(format!("after {} s: {}", began.elapsed().as_secs(), last_said(SERVER).lines().last().unwrap_or("it has said nothing yet"))));
            }
            sleep(Duration::from_millis(200));
        }
    }

    /// Whether the new control plane has opened its door in this raise. Only once it was stopped: what
    /// it writes after this was read would not be known.
    fn marked(&self) -> Result<bool, String> {
        let mark = Path::new(STORE).join("raised");
        match fs::read_to_string(&mark) {
            Ok(id) => Ok(id == self.raise.id),
            Err(e) if e.kind() == ErrorKind::NotFound => Ok(false),
            Err(e) => Err(format!("{}: {e}", mark.display())),
        }
    }

    /// From here on systemd starts the control plane of the other bundle. Before [`Step::Opened`] is in
    /// the file, always: from then on nothing keeps an earlier one from the store.
    fn unit_goes(&self, to: u32, before: u32) -> Result<(), String> {
        link(OF_SERVER, &format!("b/{to}"))?;
        put_units(&[SERVER], to, Some(before))?;
        run("systemctl", &["daemon-reload"]).map(|_| ())
    }

    fn start(&mut self) -> Result<(), Stopped> {
        let (from, to) = (self.raise.from, self.raise.to);
        self.step("the new control plane starts", |run_| {
            run_.unit_goes(to, from)?;
            if !run_.marked()? {
                run_.starts()?;
                // One that has waited long enough has opened by itself.
                run_.up(|answer| *answer == Answer::Closed(to) || *answer == Answer::Open)?;
            }
            run_.set(Step::Opened)?;
            Ok(format!("bundle {to} has opened the store and read all of it"))
        })
    }

    /// Stops the new control plane, and goes back if it has not opened its door.
    fn lead_back(&mut self) -> Result<(), Stopped> {
        self.step("the way back", |run_| {
            run("systemctl", &["stop", SERVER])?;
            let held = hold()?;
            if run_.marked()? {
                run_.unit_goes(run_.raise.to, run_.raise.from)?;
                run_.set(Step::Opened)?;
                drop(held);
                run("systemctl", &["start", SERVER])?;
                return Ok("the new control plane had opened its door already: there is none".to_owned());
            }
            delete(Path::new(BEFORE).join(ROOM))?;
            run_.set(Step::Back)?;
            Ok("the new control plane has stopped, and had taken nothing from anyone".to_owned())
        })
    }

    fn put_back(&mut self) -> Result<(), Stopped> {
        self.step("the copy goes back", |run_| {
            run("systemctl", &["stop", SERVER])?;
            let held = hold()?;
            let all = fs::read(Path::new(BEFORE).join(SUMS)).map_err(|e| format!("{BEFORE}/{SUMS}: {e}"))?;
            let all: Vec<Sums> = serde_json::from_slice(&all).map_err(|e| format!("{BEFORE}/{SUMS}: {e}"))?;
            // All of it before anything is deleted.
            for ((_, copy), sums) in trees(BEFORE).iter().zip(&all) {
                if copy::sums(copy)? != *sums {
                    return Err(format!("{} is not what was copied: its disk has lost some of it, and nothing was put back", copy.display()));
                }
            }
            for (tree, copy) in trees(BEFORE).iter().filter(|(tree, _)| tree.exists()) {
                copy::empty(tree)?;
                copy::tree(copy, tree, None)?;
            }
            run_.unit_goes(run_.raise.from, run_.raise.to)?;
            run_.set(Step::Returned)?;
            drop(held);
            Ok("the store and the secrets are what they were, byte for byte".to_owned())
        })
    }

    /// All is as it was. Nothing is put back again: the earlier control plane may have served since.
    fn returned(mut self) -> Result<Raised, Stopped> {
        let (from, to) = (self.raise.from, self.raise.to);
        self.step("the earlier control plane starts", |run_| {
            if run_.door.ask() != Answer::Open {
                run_.starts()?;
                if !run_.raise.mend {
                    run_.up(|answer| *answer == Answer::Open)?;
                }
            }
            forget(&run_.raise)?;
            Ok(format!("bundle {from} serves"))
        })?;
        if self.ask.back {
            return Ok(Raised::Done(format!("bundle {from} serves again, with the store as it was before the raise to {to}")));
        }
        let why = self.why.unwrap_or_else(|| "a run before this one found that it did not".to_owned());
        Err(Stopped::Failed {
            step: "the new control plane".to_owned(),
            why: format!("it did not come up: {why}\nBundle {from} serves again, with the store as it was, and no instance was started again"),
            again: false,
        })
    }

    // ---- Only forward. ----

    fn opened(&mut self) -> Result<(), Stopped> {
        self.step("the new control plane opens its door", |run_| {
            // Nothing puts it back any more, and it holds what a person may destroy tomorrow.
            [BEFORE, JUDGED].into_iter().try_for_each(delete)?;
            run("systemctl", &["start", SERVER])?;
            run_.up(|answer| *answer == Answer::Open)?;
            run_.set(Step::Node)?;
            Ok("it serves".to_owned())
        })
    }

    /// The agent's session is what says that it came up.
    fn node(&mut self) -> Result<(), Stopped> {
        let (from, to) = (self.raise.node, self.raise.to);
        let goes = |to: u32, before: u32| {
            link(OF_NODE, &format!("b/{to}"))?;
            put_units(&[DRAIN, AGENT], to, Some(before))?;
            run("systemctl", &["daemon-reload"])?;
            if machine::joined().is_some_and(|j| j.is_node()) {
                run("systemctl", &["reset-failed", AGENT])?;
                run("systemctl", &["restart", AGENT])?;
                within(AGENT, machine::in_session)?;
            }
            Ok::<_, String>(())
        };
        self.step("this machine's agent", |run_| {
            if run_.raise.stay && files::setting(files::AGENT, "NEXTGEN_RENEW").is_none() {
                let settings = fs::read_to_string(files::AGENT).map_err(|e| format!("{}: {e}", files::AGENT))?;
                let line = "# What runs stays on the gVisor that it was started with. Without this line, the next start of the agent begins\n# to start it again.\nNEXTGEN_RENEW=no\n";
                put(files::AGENT, (settings + line).as_bytes(), 0o644, None)?;
            }
            if let Err(why) = goes(to, from) {
                let back = goes(from, to).err().map_or_else(|| format!("the agent of bundle {from} has it again"), |e| format!("the agent of bundle {from} did not take it back: {e}"));
                return Err(format!("the agent of bundle {to} has no session: {why}\n{back}. The control plane stays on bundle {to}, and speaks with both"));
            }
            run_.set(Step::Renewed)?;
            Ok("it has its session, and what runs went on".to_owned())
        })
    }

    fn done(self) -> Result<Raised, Stopped> {
        let to = self.raise.to;
        step(self.say, "the earlier bundle's folder", || {
            // No agent of it is left. What systemd starts to let a volume go that it held for a backup is in
            // there too. The new agent has let it go before its session. Where it could not, the file stays.
            if within(AGENT, || !Path::new(FREEZE).exists()).is_err() {
                return Err(format!("{FREEZE} is there, so a volume may still be held for a backup, and what lets it go is in that folder; `journalctl -u {AGENT}` says why"));
            }
            for entry in fs::read_dir(BUNDLES).map_err(|e| format!("{BUNDLES}: {e}"))?.flatten() {
                if entry.path() != home(to) {
                    delete(entry.path())?;
                }
            }
            close()?;
            Ok("gone".to_owned())
        })?;
        let all = if Path::new(OF_SERVER).exists() { &[SERVER, DRAIN, AGENT][..] } else { &[DRAIN, AGENT] };
        for unit in kept_units(all, to, None).map_err(|why| failed("the units", why))? {
            (self.say)(Said::Met(differs(&unit, to)));
        }
        Ok(Raised::Done(format!("bundle {to} runs here")))
    }
}
