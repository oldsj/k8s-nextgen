//! The images of this node. Each is one file, `images/DIGEST.erofs`, and beside it `DIGEST.json` says
//! how it runs. The digest is the one it was asked for by, an index's or a manifest's; for a tag, the
//! manifest's that the tag came to.
//!
//! `ng-fetch` makes them, and reads all that comes from a registry. What the agent takes from it is
//! one answer of a bounded size and one file. It names neither: were a hostile image to take it over,
//! the only image it could make another of is that one.
//!
//! **Who may run an image that is here.** The file is shared by digest, the right to it is not.
//! `DIGEST.rights` has each repository and login that was shown to give it here. An instance with one
//! of those starts at once, also while the registry is away. For any other its own login asks the
//! registry for the one document with that digest: given it, the right is on the list; refused it, the
//! fault is the one it would be were the image not here. A right goes when no instance of the set has
//! its login any more, so one shown by a password holds no longer than that password's version.
//!
//! **A tag** is asked of its registry each time, with the instance's own login. The manifest it comes
//! to shows the right as that one document does, and nothing more is fetched if its image is here.
//! Beside the right stands the tag that gave the image last. While the registry is away, an instance
//! with that same repository, tag and login starts with that image, and the log says so. A refusal
//! and "there is none" are answers, and nothing starts on them.
//!
//! **Which image goes.** One goes only when the disk has less room than asked for, or less than a
//! tenth of it: first the one that was used longest ago. None goes that an execution here was
//! started from or is about to be, or that the set in force names. With nothing left to remove, half
//! of that tenth may be taken: a small image still starts. The rest is the disk's floor, which
//! executions keep to as well, and under which every fetcher is ended.

use crate::confined::{Confined, fetcher, folder, remove};
use crate::identity::sha256;
use crate::wake::Waker;
use ng_model::{Hash, Home, Zone, zone};
use ng_nodeproto::frame::{Decoder, MAX_FRAME, decode, encode};
use ng_nodeproto::local::{Built, FromFetch, Login, ToFetch};
use ng_nodeproto::v1::{Arch, At, Fault, Image, Reason, RegistryLogin, Room};
use ng_sandbox::{Dirs, Disk, group};
use rustix::event::{PollFd, PollFlags, Timespec, poll};
use rustix::fs::{CWD, Mode, OFlags, openat};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File, OpenOptions};
use std::io::{ErrorKind, Read, Write};
use std::net::Ipv6Addr;
use std::num::NonZeroU32;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt, fchown};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::{Duration, Instant, SystemTime};

/// Images fetched at once, so that a slow registry holds up no other's image. All of them together
/// may need more memory than the node keeps for itself: when it has none left, a fetch ends first.
pub const AT_ONCE: usize = 4;
/// `ng-fetch build` holds its image's names, and `mkfs.erofs` beside it those and a file at a time.
const MEMORY: u64 = 512 << 20;
const PROCESSES: u32 = 64;
const FILES: u32 = 4096;
/// Below an instance's 100: the applications that run come first.
const WEIGHT: NonZeroU32 = NonZeroU32::new(25).expect("not zero");
/// The most one step may take. A slow registry and a large image take their time; both programs also
/// have limits of their own, on processor time and on how slowly a blob may come.
const STEP_WITHIN: Duration = Duration::from_secs(3600);
/// How often a step that runs is held against the room on the disk. All fetchers share it, and none is
/// trusted to keep to its order.
const LOOK: Duration = Duration::from_millis(100);

/// What of one image's rights the set no longer names, once there are so many, goes for a new one.
const RIGHTS: usize = 64;
/// The largest document that `ng-fetch` takes from a registry.
const DOCUMENT: u64 = 4 << 20;

/// An image as an instance asks for it. All of it counts, so nobody waits on another's right.
#[derive(Clone, PartialEq, Eq)]
pub struct Ask {
    pub image: Image,
    /// Whether its registry may be at a private address.
    pub private: bool,
    pub login: Option<RegistryLogin>,
}

/// What was shown to give an image: a repository, its registry in it, and a login or none. The login is
/// a user and which version of which secret the password is.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Right {
    repository: String,
    login: Option<RegistryLogin>,
    /// The tag that gave this image, for as long as it is the last that this tag gave to this login.
    tag: Option<String>,
}

impl Right {
    /// Whether it is this one's repository and login. The tag is no part of the right.
    fn is_of(&self, ask: &Ask) -> bool {
        let Image::Oci { repository, .. } = &ask.image;
        self.repository == *repository && self.login == ask.login
    }
}

impl Ask {
    fn tag(&self) -> Option<&String> {
        let Image::Oci { at, .. } = &self.image;
        if let At::Tag(tag) = at { Some(tag) } else { None }
    }

    fn right(&self) -> Right {
        let Image::Oci { repository, .. } = &self.image;
        Right { repository: repository.clone(), login: self.login.clone(), tag: self.tag().cloned() }
    }
}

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

/// An image that could go.
struct Unused {
    used: SystemTime,
    words: PathBuf,
    bytes: u64,
}

#[derive(Default)]
struct Inner {
    /// By manifest, which is what an execution's record has.
    held: BTreeMap<Hash, Weak<()>>,
    /// The images the set in force names.
    named: Vec<Ask>,
    /// By an image's words, as `DIGEST.rights` beside them has it. One with no entry was not read yet.
    rights: BTreeMap<PathBuf, Vec<Right>>,
    /// Images on their way, with those that wait for them: one fetch for all who ask the same.
    coming: Vec<(Ask, Vec<Waiter>)>,
    /// Those of them that no thread has taken yet, oldest first, each with its password.
    queue: Vec<(Ask, Option<Login>)>,
    /// Which places for a fetcher are taken.
    busy: [bool; AT_ONCE],
}

pub struct Images {
    dirs: Dirs,
    folder: PathBuf,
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
        let images = Images { dirs: dirs.clone(), folder: dirs.images(), inner: Mutex::default() };
        images.end()?;
        for entry in fs::read_dir(&images.folder)? {
            let path = entry?.path();
            let words = path.with_extension("json");
            let gone = if path.is_dir() {
                remove(&path)
            } else if !words.exists() {
                // Its words come after the file itself.
                fs::remove_file(&path)
            } else {
                Self::rights(&mut images.lock().rights, &words);
                Ok(())
            };
            // What stays takes room and is no image. It stops no agent.
            if let Err(e) = gone {
                eprintln!("ng-agent: {}: {e}", path.display());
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

    /// The images that the set in force names. A right by a login that is not among them goes.
    pub fn name(&self, asks: Vec<Ask>) {
        let mut inner = self.lock();
        for (words, rights) in &mut inner.rights {
            let before = rights.len();
            rights.retain(|r| r.login.is_none() || asks.iter().any(|a| a.login == r.login));
            if rights.len() != before {
                self.write_rights(words, rights);
            }
        }
        inner.named = asks;
    }

    /// The rights to one image, from the disk the first time. A list that cannot be read shows none.
    fn rights<'a>(all: &'a mut BTreeMap<PathBuf, Vec<Right>>, words: &Path) -> &'a mut Vec<Right> {
        let read = || fs::read(words.with_extension("rights")).ok().and_then(|b| serde_json::from_slice(&b).ok());
        all.entry(words.to_owned()).or_insert_with(|| read().unwrap_or_default())
    }

    /// Whether this image may be run with no request to its registry.
    fn may(inner: &mut Inner, words: &Path, ask: &Ask) -> bool {
        Self::rights(&mut inner.rights, words).iter().any(|r| r.is_of(ask))
    }

    /// The words of the image that this repository and tag last gave to this login, if it is here.
    fn given(inner: &Inner, ask: &Ask) -> Option<PathBuf> {
        ask.tag()?;
        let right = ask.right();
        let mut all = inner.rights.iter().filter(|(_, rights)| rights.contains(&right));
        // Two only after a list that could not be written: which was the last is not known.
        let (Some((words, _)), None) = (all.next(), all.next()) else { return None };
        Some(words.clone())
    }

    fn shown(&self, inner: &mut Inner, words: &Path, ask: &Ask) {
        let Inner { named, rights: all, .. } = inner;
        let right = ask.right();
        if ask.tag().is_some() {
            // The image it gave before loses the tag, and keeps the right. That is on the disk first: a
            // power cut between the two leaves a tag that gave nothing, and never the older image.
            for (other, rights) in all.iter_mut().filter(|(other, rights)| *other != words && rights.contains(&right)) {
                rights.retain(|r| *r != right);
                if !rights.iter().any(|r| r.is_of(ask)) {
                    rights.push(Right { tag: None, ..right.clone() });
                }
                self.write_rights(other, rights);
            }
        }
        let rights = Self::rights(all, words);
        if rights.contains(&right) {
            return;
        }
        if rights.len() >= RIGHTS {
            // A tag that is not named any more is forgotten, and its right stays while that is named.
            let mut kept: Vec<Right> = Vec::new();
            for mut r in std::mem::take(rights) {
                if !named.iter().any(|a| a.right() == r) {
                    r.tag = None;
                }
                if named.iter().any(|a| r.is_of(a)) && !kept.contains(&r) {
                    kept.push(r);
                }
            }
            *rights = kept;
        }
        rights.push(right);
        self.write_rights(words, rights);
    }

    /// A list that is not on the disk is asked for again by the next agent, and holds for this one.
    fn write_rights(&self, words: &Path, rights: &[Right]) {
        let new = self.folder.join("rights.new");
        let write = || {
            let mut f = OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&new)?;
            f.write_all(&serde_json::to_vec(rights)?)?;
            f.sync_all()?;
            fs::rename(&new, words.with_extension("rights"))?;
            File::open(&self.folder)?.sync_all()
        };
        if let Err(e) = write() {
            eprintln!("ng-agent: who may run the image {}: {e}", words.display());
        }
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

    /// Asks for an image. The answer is there at once if the image is here and the right to it was
    /// shown; if not, its registry is asked, with what `login` gives, and the waker is woken when there
    /// is an answer. A tag is asked of its registry each time.
    pub fn get(self: &Arc<Self>, ask: &Ask, login: impl FnOnce(&RegistryLogin) -> Result<Login, Fault>, waker: &Waker) -> Receiver<Answer> {
        let (to, answer) = channel();
        let mut inner = self.lock();
        let Image::Oci { at, .. } = &ask.image;
        if let At::Digest(d) = at
            && Self::may(&mut inner, &self.words(*d), ask)
            && let Some(built) = self.here(*d)
        {
            let _ = to.send(Ok(self.ready(&mut inner, *d, built)));
            return answer;
        }
        let waiter = (to, waker.clone());
        if let Some((_, waiting)) = inner.coming.iter_mut().find(|(a, _)| a == ask) {
            waiting.push(waiter);
            return answer;
        }
        inner.coming.push((ask.clone(), vec![waiter]));
        match ask.login.as_ref().map(login).transpose() {
            Ok(login) => inner.queue.push((ask.clone(), login)),
            Err(fault) => {
                Self::answer(&mut inner, ask, &Err(fault));
                return answer;
            }
        }
        if let Some(slot) = inner.busy.iter().position(|b| !b) {
            inner.busy[slot] = true;
            let me = Arc::clone(self);
            let started = std::thread::Builder::new().name("images".to_owned()).stack_size(256 << 10).spawn(move || me.work(slot));
            if let Err(e) = started {
                eprintln!("ng-agent: a thread for images: {e}");
                inner.busy[slot] = false;
                inner.queue.pop();
                Self::answer(&mut inner, ask, &Err(failed("a thread for images", &e)));
            }
        }
        answer
    }

    fn answer(inner: &mut Inner, ask: &Ask, answer: &Answer) {
        if let Some(n) = inner.coming.iter().position(|(a, _)| a == ask) {
            for (to, waker) in inner.coming.swap_remove(n).1 {
                let _ = to.send(answer.clone());
                waker.wake();
            }
        }
    }

    /// Fetches one image after another, until none waits.
    fn work(&self, slot: usize) {
        loop {
            let (ask, login) = {
                let mut inner = self.lock();
                if inner.queue.is_empty() {
                    inner.busy[slot] = false;
                    return;
                }
                inner.queue.remove(0)
            };
            let since = Instant::now();
            let fetch = || {
                let built = self.bring(&ask, &login, slot);
                // Before anything else goes for its room.
                if let Err(e) = remove(&self.part(slot)) {
                    eprintln!("ng-agent: {}: {e}", self.part(slot).display());
                }
                built
            };
            let mut built = fetch();
            if let Err(Fault { reason: Reason::NoRoom { of: Room::Disk, need, .. }, .. }) = &built
                && self.make_room(*need).is_ok_and(|(_, removed)| removed)
            {
                built = fetch();
            }
            match &built {
                Ok((digest, _, b, how)) => eprintln!("ng-agent: image {}: {} bytes, {how} in {} ms", hex(*digest), b.bytes, since.elapsed().as_millis()),
                Err(fault) => eprintln!("ng-agent: an image was not fetched: {fault:?}"),
            }
            let mut inner = self.lock();
            let answer = built.map(|(digest, _hold, b, _)| {
                self.shown(&mut inner, &self.words(digest), &ask);
                self.ready(&mut inner, digest, b)
            });
            Self::answer(&mut inner, &ask, &answer);
        }
    }

    fn part(&self, slot: usize) -> PathBuf {
        self.folder.join(format!("part-{slot}"))
    }

    /// Has the right to an image that is here shown, and fetches any other. With what the image is, the
    /// digest it is here by, what keeps it, and what was done.
    fn bring(&self, ask: &Ask, login: &Option<Login>, slot: usize) -> Result<(Hash, Hold, Built, &'static str), Fault> {
        let (part, user) = (self.part(slot), fetcher(u32::try_from(slot).unwrap_or(0)));
        folder(&part, user).map_err(|e| failed("an image's folder", &e))?;
        let arch = arch().ok_or_else(|| Fault::internal("no release is made for this processor"))?;
        let mut order = ToFetch { image: ask.image.clone(), private: ask.private, arch, login: login.clone(), most: DOCUMENT };
        let here = |digest: Hash| {
            let mut inner = self.lock();
            // It stays while its right is shown.
            self.here(digest).map(|built| (digest, Self::hold_in(&mut inner, built.manifest), built))
        };
        let Image::Oci { repository, at } = &ask.image;
        let mut found = if let At::Digest(d) = at { here(*d) } else { None };
        if found.is_some() || ask.tag().is_some() {
            let document = match self.step("show", &order, slot, user)? {
                FromFetch::Shown { document } => document,
                FromFetch::Away(fault) => {
                    // In two steps: `here` takes the lock again.
                    let words = Self::given(&self.lock(), ask);
                    let Some((digest, hold, built)) = words.and_then(|w| manifest_of(&w)).and_then(here) else { return Err(fault) };
                    let why = fault.detail.as_ref().map(ToString::to_string).unwrap_or_default();
                    eprintln!("ng-agent: the registry of {repository:?} was not reached, or cannot answer now ({why}): its tag {:?} starts as {}, which it gave before", ask.tag().map_or("", String::as_str), hex(digest));
                    return Ok((digest, hold, built, "started with no answer of its registry"));
                }
                FromFetch::Pulled { .. } | FromFetch::Built(_) | FromFetch::Failed(_) => return Err(Fault::internal("ng-fetch show answered something else")),
            };
            let digest = found.as_ref().map_or(document, |(digest, ..)| *digest);
            // The registry's bytes, and not the word of a program that read them.
            let f = theirs(&part.join(hex(digest)), user, DOCUMENT).map_err(|e| failed("what shows the right to an image", &e))?;
            let mut bytes = Vec::new();
            f.take(DOCUMENT).read_to_end(&mut bytes).map_err(|e| failed("what shows the right to an image", &e))?;
            if sha256(&bytes) != digest {
                return Err(Fault::internal("ng-fetch show left another document than was asked for"));
            }
            if let Some((digest, hold, built)) = found.take().or_else(|| here(digest)) {
                return Ok((digest, hold, built, "shown"));
            }
            // What the tag came to is what is fetched, also if it moves meanwhile.
            order.image = Image::Oci { repository: repository.clone(), at: At::Digest(digest) };
        }
        (order.most, _) = self.make_room(0)?;
        let FromFetch::Pulled { manifest } = self.step("pull", &order, slot, user)? else {
            return Err(Fault::internal("ng-fetch pull answered something else"));
        };
        // By the digest that was asked for, and always, also when `pull` names an image that is here: its
        // word alone does not make that one this one. `build` checks the chain from the digest again.
        let Image::Oci { at: At::Digest(digest), .. } = order.image else {
            return Err(Fault::internal("an image is fetched by its digest"));
        };
        order.login = None;
        // What `pull` brought is on the disk by now.
        (order.most, _) = self.make_room(0)?;
        let FromFetch::Built(built) = self.step("build", &order, slot, user)? else {
            return Err(Fault::internal("ng-fetch build answered something else"));
        };
        if built.manifest != manifest {
            return Err(Fault::internal("the two steps of ng-fetch name two manifests"));
        }
        let hold = self.hold(manifest);
        self.take(&part, &built, user, digest).map_err(|e| failed("taking an image", &e))?;
        Ok((digest, hold, built, "fetched"))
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
            network: step != "build",
            apart: Some(&self.dirs),
            stays: false,
        };
        let order = encode(order).map_err(|e| failed("the order to ng-fetch", &e))?;
        // Each time, since a provider gives a home another network when it likes.
        let homes = if how.network { homes().map_err(|e| failed("this machine's own addresses", &e))? } else { Vec::new() };
        let words: Vec<&str> = [step].into_iter().chain(homes.iter().map(String::as_str)).collect();
        let run = || {
            let mut child =
                how.command(&self.dirs.programs, "ng-fetch", &words)?.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn()?;
            let answer = talk(&mut child, &order, &self.folder);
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
        let f = theirs(&from, user, built.bytes)?;
        if f.metadata()?.len() != built.bytes {
            return Err(std::io::Error::other("it is not the file that ng-fetch told of"));
        }
        fchown(&f, Some(0), Some(0))?;
        f.set_permissions(fs::Permissions::from_mode(0o400))?;
        fs::rename(&from, self.file(digest))?;
        let new = self.folder.join("words.new");
        let mut f = OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&new)?;
        f.write_all(&serde_json::to_vec(built)?)?;
        f.sync_all()?;
        fs::rename(&new, self.words(digest))?;
        File::open(&self.folder)?.sync_all()
    }

    /// Removes images until so many bytes are free beside the part that stays free, or none if all of
    /// them would not be enough. How many more an image may take then, and whether any went.
    pub fn make_room(&self, need: u64) -> Result<(u64, bool), Fault> {
        let mut inner = self.lock();
        let look = || Disk::of(&self.folder).map_err(|e| failed("the node's disk", &e));
        let mut unused = self.unused(&mut inner).map_err(|e| failed("the images", &e))?;
        let (mut disk, all) = (look()?, unused.iter().map(|u| u.bytes).sum::<u64>());
        // Not for one that would not fit then either: whoever makes an image says what it needs.
        if disk.free.saturating_add(all) < need.saturating_add(disk.floor) {
            disk.has(need)?;
        }
        let mut removed = false;
        while disk.free < need.saturating_add(2 * disk.floor)
            && let Some(Unused { words, .. }) = unused.pop()
        {
            Self::remove_one(&mut inner, &words).map_err(|e| failed("removing an image", &e))?;
            removed = true;
            disk = look()?;
        }
        disk.has(1).or_else(|_| disk.has(need.max(1)))?;
        Ok((disk.free - disk.floor, removed))
    }

    /// The images that are neither in use nor named, the one used longest ago last.
    fn unused(&self, inner: &mut Inner) -> std::io::Result<Vec<Unused>> {
        inner.held.retain(|_, h| h.strong_count() > 0);
        let words = |a: &Ask| match &a.image {
            Image::Oci { at: At::Digest(d), .. } => Some(self.words(*d)),
            Image::Oci { at: At::Tag(_), .. } => Self::given(inner, a),
        };
        let named: BTreeSet<PathBuf> = inner.named.iter().filter_map(words).collect();
        let mut all = Vec::new();
        for entry in fs::read_dir(&self.folder)? {
            let words = entry?.path();
            if words.extension().is_none_or(|e| e != "json") || named.contains(&words) {
                continue;
            }
            // One that cannot be read is of no use to anyone.
            let built = serde_json::from_slice::<Built>(&fs::read(&words)?).ok();
            let used = if built.is_some() { fs::metadata(&words)?.modified()? } else { SystemTime::UNIX_EPOCH };
            if built.is_none_or(|b| !inner.held.contains_key(&b.manifest)) {
                let bytes = fs::metadata(words.with_extension("erofs")).map_or(0, |m| m.blocks() * 512);
                all.push(Unused { used, words, bytes });
            }
        }
        all.sort_by_key(|u| std::cmp::Reverse(u.used));
        Ok(all)
    }

    fn remove_one(inner: &mut Inner, words: &Path) -> std::io::Result<()> {
        eprintln!("ng-agent: the image {} goes: the disk needs its room, and nothing uses it", words.display());
        let gone = |kind| match fs::remove_file(words.with_extension(kind)) {
            Err(e) if e.kind() != ErrorKind::NotFound => Err(e),
            Ok(()) | Err(_) => Ok(()),
        };
        // Nobody's right outlives it: were it fetched again, each would be shown again.
        inner.rights.remove(words);
        gone("rights")?;
        gone("json")?;
        gone("erofs")
    }
}

/// The networks that this machine has a public IPv6 address in, each by its first address. A tenant
/// must not learn of what is there by an image's name, no more than of a private address.
fn homes() -> std::io::Result<Vec<String>> {
    match fs::read_to_string("/proc/net/if_inet6") {
        // A kernel started without IPv6.
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(Vec::new()),
        all => homes_in(&all?),
    }
}

fn homes_in(all: &str) -> std::io::Result<Vec<String>> {
    let address = |line: &str| line.split_whitespace().next().and_then(|a| u128::from_str_radix(a, 16).ok()).map(Ipv6Addr::from_bits);
    let all: Option<Vec<Ipv6Addr>> = all.lines().map(address).collect();
    let all = all.ok_or_else(|| std::io::Error::other("/proc/net/if_inet6 has a line that is no address"))?;
    let public = all.into_iter().filter(|a| zone((*a).into()) == Some(Zone::Public));
    let homes: BTreeSet<Home> = public.map(Home::around).collect();
    Ok(homes.into_iter().map(|home| home.first().to_string()).collect())
}

/// The manifest of the image with these words.
fn manifest_of(words: &Path) -> Option<Hash> {
    serde_json::from_slice::<Built>(&fs::read(words).ok()?).ok().map(|built| built.manifest)
}

/// Opens a file that a fetcher left, if it is one, of no more than so many bytes and the fetcher's own.
fn theirs(path: &Path, user: u32, most: u64) -> std::io::Result<File> {
    let f = File::from(openat(CWD, path, OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC, Mode::empty())?);
    let is = f.metadata()?;
    if !is.is_file() || is.nlink() != 1 || is.uid() != user || is.len() > most {
        return Err(std::io::Error::other("it is not the file that ng-fetch told of"));
    }
    Ok(f)
}

/// Gives `ng-fetch` its order and reads its one answer. If the disk of this folder reaches its floor
/// before that, the answer is that there is no room.
fn talk(child: &mut std::process::Child, order: &[u8], disk: &Path) -> Result<FromFetch, String> {
    let until = Instant::now() + STEP_WITHIN;
    let (Some(mut to), Some(mut from)) = (child.stdin.take(), child.stdout.take()) else { return Err("it has no pipes".to_owned()) };
    match to.write_all(order) {
        // One that ends before it has read all is heard below.
        Err(e) if e.kind() != ErrorKind::BrokenPipe => return Err(e.to_string()),
        Ok(()) | Err(_) => {}
    }
    drop(to);
    let mut decoder = Decoder::new(MAX_FRAME);
    loop {
        if let Err(fault) = Disk::of(disk).map_err(|e| e.to_string())?.has(0) {
            return Ok(FromFetch::Failed(fault));
        }
        if until <= Instant::now() {
            return Err("it took too long".to_owned());
        }
        let limit = Timespec { tv_sec: 0, tv_nsec: LOOK.subsec_nanos().into() };
        match poll(&mut [PollFd::new(&from, PollFlags::IN)], Some(&limit)) {
            Ok(0) | Err(rustix::io::Errno::INTR) => continue,
            Ok(_) => {}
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

#[cfg(test)]
mod tests {
    use super::*;

    fn by_tag(repository: &str, tag: &str, secret: Option<u8>) -> Ask {
        let login = secret.map(|n| RegistryLogin { user: "someone".to_owned(), secret: ng_model::Id([n; 16]), version: 1, field: "password".to_owned() });
        Ask { image: Image::Oci { repository: repository.to_owned(), at: At::Tag(tag.to_owned()) }, private: false, login }
    }

    #[test]
    fn what_a_tag_gave_is_for_the_login_it_was_given_to() {
        let state = std::env::temp_dir().join(format!("ng-agent-tags-{}", std::process::id()));
        let dirs = Dirs { state: state.clone(), run: state.clone(), programs: state.clone(), runtime: state.clone() };
        fs::create_dir_all(dirs.images()).expect("a folder");
        let images = Images { folder: dirs.images(), dirs, inner: Mutex::default() };
        let (old, new) = (images.words(Hash([1; 32])), images.words(Hash([2; 32])));
        let given = |ask: &Ask| Images::given(&images.lock(), ask);
        // What an agent that starts reads from the disk.
        let start = || {
            let mut inner = images.lock();
            inner.rights.clear();
            for words in [&old, &new] {
                Images::rights(&mut inner.rights, words);
            }
        };
        let (one, other) = (by_tag("a.example/app", "1", Some(1)), by_tag("a.example/app", "1", Some(2)));
        images.shown(&mut images.lock(), &old, &one);
        start();
        assert_eq!(given(&one), Some(old.clone()));
        for ask in [&other, &by_tag("a.example/app", "1", None), &by_tag("a.example/app", "2", Some(1)), &by_tag("b.example/app", "1", Some(1))] {
            assert_eq!(given(ask), None);
        }

        // The tag moves on for one of them.
        images.shown(&mut images.lock(), &old, &other);
        images.shown(&mut images.lock(), &new, &one);
        start();
        assert_eq!((given(&one), given(&other)), (Some(new.clone()), Some(old.clone())));
        assert!(Images::may(&mut images.lock(), &old, &one), "the right to the older image stays");

        // With its login, and with its image, it goes.
        images.name(vec![one.clone()]);
        start();
        assert_eq!((given(&one), given(&other)), (Some(new.clone()), None));
        Images::remove_one(&mut images.lock(), &new).expect("removed");
        start();
        assert_eq!(given(&one), None);
        fs::remove_dir_all(state).expect("removed");
    }

    #[test]
    fn the_networks_of_the_machines_public_addresses() {
        let all = "00000000000000000000000000000001 01 80 10 80       lo\n\
                   20010db8000122030000000000000007 02 40 00 00     eth0\n\
                   20010db800012203fedcba9876543210 02 40 00 01     eth0\n\
                   20010db800022203fedcba9876543210 03 80 00 80      wg0\n\
                   fd000000000000000000000000000001 02 40 00 80     eth0\n\
                   fe800000000000005054fffe00000001 02 40 20 80     eth0\n";
        assert_eq!(homes_in(all).expect("read"), ["2001:db8:1:2200::", "2001:db8:2:2200::"]);
        assert!(homes_in("what is this\n").is_err());
    }
}
