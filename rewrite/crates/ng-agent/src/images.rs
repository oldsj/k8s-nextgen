//! The images of this node. Each is one file, `images/DIGEST.erofs`, and beside it `DIGEST.json` says
//! how it runs. The digest is the one it was asked for by, an index's or a manifest's; for a tag, the
//! manifest's that the tag came to.
//!
//! `ng-fetch` makes them, and reads all that comes from a registry. What the agent takes from it is
//! one answer of a bounded size and one file. It names neither: were a hostile image to take it over,
//! the only image it could make another of is that one.
//!
//! **Which image goes.** One goes only when the disk has less room than asked for, or less than a
//! tenth of it: first the one that was used longest ago. None goes that an execution here was
//! started from or is about to be, or that the set in force names.

use crate::confined::{Confined, fetcher, folder};
use crate::wake::Waker;
use ng_model::Hash;
use ng_nodeproto::frame::{Decoder, MAX_FRAME, decode, encode};
use ng_nodeproto::local::{Built, FromFetch, ToFetch};
use ng_nodeproto::v1::{Arch, At, Fault, Image, Reason, Room};
use ng_sandbox::{Dirs, group};
use rustix::event::{PollFd, PollFlags, Timespec, poll};
use rustix::fs::{CWD, Mode, OFlags, openat};
use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File};
use std::io::{ErrorKind, Read, Write};
use std::num::NonZeroU32;
use std::os::unix::fs::{MetadataExt, PermissionsExt, fchown};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::{Duration, Instant, SystemTime};

/// Images fetched at once, so that a slow registry holds up no other's image. All of them together
/// may need more memory than the node keeps for itself: when it has none left, a fetch ends first.
const AT_ONCE: usize = 4;
/// `ng-fetch build` holds its image's names, and `mkfs.erofs` beside it those and a file at a time.
const MEMORY: u64 = 512 << 20;
const PROCESSES: u32 = 64;
const FILES: u32 = 4096;
/// Below an instance's 100: the applications that run come first.
const WEIGHT: NonZeroU32 = NonZeroU32::new(25).expect("not zero");
/// The most one step may take. A slow registry and a large image take their time; both programs also
/// have limits of their own, on processor time and on how slowly a blob may come.
const STEP_WITHIN: Duration = Duration::from_secs(3600);
/// This part of the disk stays free of images.
const FREE_PART: u64 = 10;

/// An image that is here, and stays for as long as this does.
#[derive(Clone)]
pub struct Ready {
    pub file: PathBuf,
    pub built: Built,
    /// Never read: that it is there keeps the image.
    _hold: Hold,
}

/// While one of these is there, no image of its manifest is removed.
pub type Hold = Arc<()>;
type Answer = Result<Ready, Fault>;
type Waiter = (Sender<Answer>, Waker);

#[derive(Default)]
struct Inner {
    /// By manifest, which is what an execution's record has.
    held: BTreeMap<Hash, Weak<()>>,
    /// The digests the set in force names.
    named: BTreeSet<Hash>,
    /// Images on their way, with those that wait for them: one fetch for all.
    coming: Vec<(Image, Vec<Waiter>)>,
    /// Those of them that no thread has taken yet, oldest first.
    queue: Vec<Image>,
    /// Which places for a fetcher are taken.
    busy: [bool; AT_ONCE],
}

pub struct Images {
    folder: PathBuf,
    programs: PathBuf,
    inner: Mutex<Inner>,
}

fn hex(hash: Hash) -> String {
    hash.0.iter().map(|b| format!("{b:02x}")).collect()
}

fn failed(what: &str, e: &dyn std::fmt::Display) -> Fault {
    Fault::internal(&format!("{what}: {e}"))
}

fn group_of(slot: usize) -> String {
    format!("fetch-{slot}")
}

pub fn arch() -> Option<Arch> {
    match std::env::consts::ARCH {
        "x86_64" => Some(Arch::Amd64),
        "aarch64" => Some(Arch::Arm64),
        _ => None,
    }
}

impl Images {
    /// Ends the fetchers of an agent before this one, and removes what they had not finished.
    pub fn new(dirs: &Dirs) -> std::io::Result<Images> {
        let images = Images { folder: dirs.state.join("images"), programs: dirs.programs.clone(), inner: Mutex::default() };
        fs::create_dir_all(&images.folder)?;
        images.end()?;
        for entry in fs::read_dir(&images.folder)? {
            let path = entry?.path();
            if path.is_dir() {
                fs::remove_dir_all(&path)?;
            } else if !path.with_extension("json").exists() {
                // Its words come after the file itself.
                fs::remove_file(&path)?;
            }
        }
        Ok(images)
    }

    /// Ends every fetcher that runs.
    pub fn end(&self) -> std::io::Result<()> {
        (0..AT_ONCE).try_for_each(|slot| group::end(&group_of(slot)))
    }

    fn lock(&self) -> MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn file(&self, digest: Hash) -> PathBuf {
        self.folder.join(format!("{}.erofs", hex(digest)))
    }

    fn words(&self, digest: Hash) -> PathBuf {
        self.folder.join(format!("{}.json", hex(digest)))
    }

    /// The words of the image asked for by this digest, if it is here whole.
    fn here(&self, digest: Hash) -> Option<Built> {
        let built: Built = serde_json::from_slice(&fs::read(self.words(digest)).ok()?).ok()?;
        fs::metadata(self.file(digest)).is_ok_and(|m| m.len() == built.bytes).then_some(built)
    }

    /// The digests that the set in force names.
    pub fn name(&self, digests: BTreeSet<Hash>) {
        self.lock().named = digests;
    }

    fn hold_in(inner: &mut Inner, manifest: Hash) -> Hold {
        let held = inner.held.get(&manifest).and_then(Weak::upgrade).unwrap_or_default();
        inner.held.insert(manifest, Arc::downgrade(&held));
        inner.held.retain(|_, h| h.strong_count() > 0);
        held
    }

    /// Keeps the image an execution was started from.
    pub fn hold(&self, manifest: Hash) -> Hold {
        Self::hold_in(&mut self.lock(), manifest)
    }

    fn ready(&self, inner: &mut Inner, digest: Hash, built: Built) -> Ready {
        // Its last use, for the choice of what goes. If this fails, it goes sooner.
        let _ = File::open(self.words(digest)).and_then(|f| f.set_modified(SystemTime::now()));
        Ready { file: self.file(digest), _hold: Self::hold_in(inner, built.manifest), built }
    }

    /// Asks for an image. The answer is there at once if the image is here; if not, it is fetched, and
    /// the waker is woken when there is an answer. A tag is asked of its registry each time.
    pub fn get(self: &Arc<Self>, image: &Image, waker: &Waker) -> Receiver<Answer> {
        let (to, answer) = channel();
        let mut inner = self.lock();
        let Image::Oci { at, .. } = image;
        if let At::Digest(d) = at
            && let Some(built) = self.here(*d)
        {
            let _ = to.send(Ok(self.ready(&mut inner, *d, built)));
            return answer;
        }
        let waiter = (to, waker.clone());
        if let Some((_, waiting)) = inner.coming.iter_mut().find(|(i, _)| i == image) {
            waiting.push(waiter);
            return answer;
        }
        inner.coming.push((image.clone(), vec![waiter]));
        inner.queue.push(image.clone());
        if let Some(slot) = inner.busy.iter().position(|b| !b) {
            inner.busy[slot] = true;
            let me = Arc::clone(self);
            let started = std::thread::Builder::new().name("images".to_owned()).stack_size(256 << 10).spawn(move || me.work(slot));
            if let Err(e) = started {
                eprintln!("ng-agent: a thread for images: {e}");
                inner.busy[slot] = false;
                inner.queue.pop();
                Self::answer(&mut inner, image, &Err(failed("a thread for images", &e)));
            }
        }
        answer
    }

    fn answer(inner: &mut Inner, image: &Image, answer: &Answer) {
        if let Some(n) = inner.coming.iter().position(|(i, _)| i == image) {
            for (to, waker) in inner.coming.swap_remove(n).1 {
                let _ = to.send(answer.clone());
                waker.wake();
            }
        }
    }

    /// Fetches one image after another, until none waits.
    fn work(&self, slot: usize) {
        loop {
            let image = {
                let mut inner = self.lock();
                if inner.queue.is_empty() {
                    inner.busy[slot] = false;
                    return;
                }
                inner.queue.remove(0)
            };
            let since = Instant::now();
            let mut built = self.fetch(&image, slot);
            if let Err(Fault { reason: Reason::NoRoom { of: Room::Disk, need, .. }, .. }) = &built
                && self.make_room(*need).is_ok_and(|(_, removed)| removed)
            {
                built = self.fetch(&image, slot);
            }
            let _ = fs::remove_dir_all(self.part(slot));
            match &built {
                Ok((digest, b)) => eprintln!("ng-agent: image {}: {} bytes, fetched in {} ms", hex(*digest), b.bytes, since.elapsed().as_millis()),
                Err(fault) => eprintln!("ng-agent: an image was not fetched: {fault:?}"),
            }
            let mut inner = self.lock();
            let answer = built.map(|(digest, b)| self.ready(&mut inner, digest, b));
            Self::answer(&mut inner, &image, &answer);
        }
    }

    fn part(&self, slot: usize) -> PathBuf {
        self.folder.join(format!("part-{slot}"))
    }

    /// Fetches it. With what it is, the digest it is here by.
    fn fetch(&self, image: &Image, slot: usize) -> Result<(Hash, Built), Fault> {
        let (part, user) = (self.part(slot), fetcher(u32::try_from(slot).unwrap_or(0)));
        folder(&part, user).map_err(|e| failed("an image's folder", &e))?;
        let (most, _) = self.make_room(0)?;
        let arch = arch().ok_or_else(|| Fault::internal("no release is made for this processor"))?;
        let mut order = ToFetch { image: image.clone(), arch, login: None, most };
        let FromFetch::Pulled { manifest } = self.step("pull", &order, slot, user)? else {
            return Err(Fault::internal("ng-fetch pull answered something else"));
        };
        let Image::Oci { at, .. } = &mut order.image;
        let digest = match at {
            At::Digest(d) => *d,
            At::Tag(_) => manifest,
        };
        // By the declared digest, and always, also when `pull` names an image that is here: its word
        // alone does not make that one this one. `build` checks the chain from the digest again.
        *at = At::Digest(digest);
        let FromFetch::Built(built) = self.step("build", &order, slot, user)? else {
            return Err(Fault::internal("ng-fetch build answered something else"));
        };
        if built.manifest != manifest {
            return Err(Fault::internal("the two steps of ng-fetch name two manifests"));
        }
        self.take(&part, &built, user, digest).map_err(|e| failed("taking an image", &e))?;
        Ok((digest, built))
    }

    /// One run of `ng-fetch`, to its answer. Nothing of it runs any more when this returns.
    fn step(&self, step: &'static str, order: &ToFetch, slot: usize, user: u32) -> Result<FromFetch, Fault> {
        let group = group_of(slot);
        let how = Confined {
            group: &group,
            user,
            folder: &self.part(slot),
            memory: MEMORY,
            processes: PROCESSES,
            weight: WEIGHT,
            files: FILES,
            ends_first: true,
            network: step == "pull",
        };
        let order = encode(order).map_err(|e| failed("the order to ng-fetch", &e))?;
        let run = || {
            let mut child =
                how.command(&self.programs, "ng-fetch", &[step])?.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn()?;
            let answer = talk(&mut child, &order, Instant::now() + STEP_WITHIN);
            let events = fs::read_to_string(group::path(&group).join("memory.events")).unwrap_or_default();
            group::end(&group)?;
            let status = child.wait()?;
            Ok::<_, std::io::Error>((answer, status, events, child.stderr.take()))
        };
        let (answer, status, events, says) = run().map_err(|e| {
            let _ = group::end(&group);
            failed("running ng-fetch", &e)
        })?;
        match answer {
            Ok(FromFetch::Failed(fault)) => Err(fault),
            Ok(answer) => Ok(answer),
            Err(why) => {
                let killed = events.lines().any(|l| l.strip_prefix("oom_kill ").is_some_and(|n| n != "0"));
                let memory = if killed { "; it needed more memory than it may have" } else { "" };
                let mut said = Vec::new();
                // Every writer has gone, so this ends.
                let _ = says.map(|s| s.take(400).read_to_end(&mut said));
                let said = String::from_utf8_lossy(&said);
                Err(Fault::internal(&format!("ng-fetch {step} gave no answer: {why}, {status}{memory} {}", said.trim())))
            }
        }
    }

    /// Takes the file that `build` made. No process of its user is left, so it changes no more.
    fn take(&self, part: &Path, built: &Built, user: u32, digest: Hash) -> std::io::Result<()> {
        // Beside `make_room`, which would take a file without its words for nothing.
        let _held = self.lock();
        if self.here(digest).is_some() {
            return Ok(());
        }
        let from = part.join("image.erofs");
        let f = File::from(openat(CWD, &from, OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC, Mode::empty())?);
        let is = f.metadata()?;
        if !is.is_file() || is.nlink() != 1 || is.uid() != user || is.len() != built.bytes {
            return Err(std::io::Error::other("it is not the file that ng-fetch told of"));
        }
        fchown(&f, Some(0), Some(0))?;
        f.set_permissions(fs::Permissions::from_mode(0o400))?;
        fs::rename(&from, self.file(digest))?;
        let new = self.folder.join("words.new");
        let mut f = File::create(&new)?;
        f.write_all(&serde_json::to_vec(built)?)?;
        f.sync_all()?;
        fs::rename(&new, self.words(digest))?;
        File::open(&self.folder)?.sync_all()
    }

    /// Removes images until so many bytes are free beside the part that stays free. How many more
    /// an image may take then, and whether any went.
    pub fn make_room(&self, need: u64) -> Result<(u64, bool), Fault> {
        let mut inner = self.lock();
        let mut removed = false;
        loop {
            let disk = rustix::fs::statvfs(&self.folder).map_err(|e| failed("the node's disk", &e))?;
            let (free, stays) = (disk.f_bavail * disk.f_frsize, disk.f_blocks * disk.f_frsize / FREE_PART);
            if free < need.saturating_add(stays) && self.remove_one(&mut inner).map_err(|e| failed("removing an image", &e))? {
                removed = true;
                continue;
            }
            // With nothing left to remove, half of the part that stays may go: a small image still
            // starts, and the agent can still write its records.
            let most = free.saturating_sub(stays / 2);
            if most == 0 {
                return Err(Fault { reason: Reason::NoRoom { of: Room::Disk, need: need.max(stays / 2), free }, detail: None });
            }
            return Ok((most, removed));
        }
    }

    /// Removes the image that was used longest ago. False: every one is in use or named.
    fn remove_one(&self, inner: &mut Inner) -> std::io::Result<bool> {
        inner.held.retain(|_, h| h.strong_count() > 0);
        let named: BTreeSet<PathBuf> = inner.named.iter().map(|d| self.words(*d)).collect();
        let mut oldest: Option<(SystemTime, PathBuf)> = None;
        for entry in fs::read_dir(&self.folder)? {
            let words = entry?.path();
            if words.extension().is_none_or(|e| e != "json") || named.contains(&words) {
                continue;
            }
            // One that cannot be read is of no use to anyone.
            let built = serde_json::from_slice::<Built>(&fs::read(&words)?).ok();
            let used = if built.is_some() { fs::metadata(&words)?.modified()? } else { SystemTime::UNIX_EPOCH };
            if built.is_none_or(|b| !inner.held.contains_key(&b.manifest)) && oldest.as_ref().is_none_or(|(then, _)| used < *then) {
                oldest = Some((used, words));
            }
        }
        let Some((_, words)) = oldest else { return Ok(false) };
        eprintln!("ng-agent: the image {} goes: the disk needs its room, and nothing uses it", words.display());
        fs::remove_file(&words)?;
        match fs::remove_file(words.with_extension("erofs")) {
            Err(e) if e.kind() != ErrorKind::NotFound => Err(e),
            Ok(()) | Err(_) => Ok(true),
        }
    }
}

/// Gives `ng-fetch` its order and reads its one answer.
fn talk(child: &mut std::process::Child, order: &[u8], until: Instant) -> Result<FromFetch, String> {
    let (Some(mut to), Some(mut from)) = (child.stdin.take(), child.stdout.take()) else { return Err("it has no pipes".to_owned()) };
    match to.write_all(order) {
        // One that ends before it has read all is heard below.
        Err(e) if e.kind() != ErrorKind::BrokenPipe => return Err(e.to_string()),
        Ok(()) | Err(_) => {}
    }
    drop(to);
    let mut decoder = Decoder::new(MAX_FRAME);
    loop {
        let left = until.saturating_duration_since(Instant::now());
        let limit = Timespec { tv_sec: left.as_secs().cast_signed(), tv_nsec: left.subsec_nanos().into() };
        match poll(&mut [PollFd::new(&from, PollFlags::IN)], Some(&limit)) {
            Ok(0) => return Err("it took too long".to_owned()),
            Ok(_) | Err(rustix::io::Errno::INTR) => {}
            Err(e) => return Err(e.to_string()),
        }
        let n = from.read(decoder.space()).map_err(|e| e.to_string())?;
        if n == 0 {
            return Err("it ended".to_owned());
        }
        if let Some(payload) = decoder.filled(n).map_err(|e| e.to_string())? {
            return decode(&payload).map_err(|e| e.to_string());
        }
    }
}
