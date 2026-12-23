//! The folder the values are in: beside the store, never inside it, so a copy of the store holds
//! none.
//!
//! A version is one file, named by its tenant's identity, its secret's and its number, sealed under
//! a key of the root key with that name: moved to another name, or changed, it does not open. It is
//! written whole under another name, synced and renamed before the store's entry that names it.
//! A file goes only when the store has recorded that its version was destroyed or its secret
//! deleted, or has answered that the entry which was to name it was not written. The highest number
//! of a secret is kept then too, as a file with nothing in it, so that no number is given a second
//! value beside a copy of the store that is older than the folder.
//!
//! A version of a controller's own secret is made here. Beside its one field it has the mark that
//! tells whose it is, by a name that no person can give a field.
//!
//! The file `key` is a text that is known, sealed under the same key: a root key that does not open
//! it is another cluster's, and is refused before anything is written.

use crate::NoValue;
use ng_apitypes::SecretValue;
use ng_admission::{Field, Made, Make, Own, Sealing, Vault};
use ng_crypto::SealKey;
use ng_model::Id;
use std::collections::{BTreeMap, HashMap};
use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::{ErrorKind, Write};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

const KEY: &str = "key";
const KNOWN: &[u8] = b"the values of this cluster's secrets";
/// What a file is while it is written.
const PART: &str = ".part";
/// The field with the mark: a keyed digest over the controller, the secret's name and the other
/// fields. A store that is made anew beside these values will take a controller's own secret only
/// by it (ADR 0029).
const MARK: &str = ".mark";
/// The one form there is of a version's file: this byte, then what is sealed.
const FORM: u8 = 1;

pub(crate) struct Folder {
    key: SealKey,
    /// None: the values are held in memory alone.
    dir: Option<PathBuf>,
    held: Mutex<Held>,
}

#[derive(Default)]
struct Held {
    versions: BTreeMap<(Id, u64), Version>,
    /// What each tenant's versions take that the store names.
    tenants: HashMap<Id, u64>,
}

struct Version {
    tenant: Id,
    /// 0: its value is gone, and the number stays taken.
    bytes: u64,
    /// Whether the store names it, as far as this process has seen.
    recorded: bool,
    /// The file's content, where there is no folder.
    here: Vec<u8>,
    /// What its fields are like, once somebody asked.
    fields: Option<Arc<[Field]>>,
}

fn hex(id: Id) -> String {
    id.0.iter().map(|b| format!("{b:02x}")).collect()
}

fn unhex(s: &str) -> Option<Id> {
    let mut id = [0; 16];
    for (i, b) in id.iter_mut().enumerate() {
        *b = u8::from_str_radix(s.get(2 * i..2 * i + 2)?, 16).ok()?;
    }
    Some(Id(id))
}

fn name(tenant: Id, secret: Id, version: u64) -> String {
    format!("{}.{}.{version}", hex(tenant), hex(secret))
}

fn parsed(file: &str) -> Option<(Id, Id, u64)> {
    let mut parts = file.split('.');
    let (tenant, secret, version) = (unhex(parts.next()?)?, unhex(parts.next()?)?, parts.next()?.parse().ok()?);
    (name(tenant, secret, version) == file).then_some((tenant, secret, version))
}

fn said(path: &Path, e: &std::io::Error) -> String {
    format!("{}: {e}", path.display())
}

/// Whether a folder's values are sealed under a key; false when there is no such folder yet. It
/// writes nothing, so it is asked before the store is opened.
pub fn check(dir: &Path, key: &SealKey) -> Result<bool, String> {
    match fs::read(dir.join(KEY)) {
        Ok(sealed) if key.open(KEY.as_bytes(), &sealed).as_deref() == Some(KNOWN) => Ok(true),
        Ok(_) => Err(format!("the root key is not the one that the values in {} are sealed under", dir.display())),
        Err(e) if e.kind() == ErrorKind::NotFound => {
            let held = match fs::read_dir(dir) {
                Ok(files) => files.filter_map(Result::ok).any(|f| !f.file_name().to_string_lossy().ends_with(PART)),
                Err(e) if e.kind() == ErrorKind::NotFound => false,
                Err(e) => return Err(said(dir, &e)),
            };
            if held { Err(format!("{} holds files and no file `{KEY}`, so nothing tells whether the root key is theirs", dir.display())) } else { Ok(false) }
        }
        Err(e) => Err(said(&dir.join(KEY), &e)),
    }
}

/// Writes a file whole or not at all, for good.
fn write(dir: &Path, name: &str, content: &[u8]) -> Result<(), String> {
    let part = dir.join(format!("{name}{PART}"));
    let made = OpenOptions::new().write(true).create_new(true).mode(0o600).open(&part).and_then(|mut f| {
        f.write_all(content)?;
        f.sync_all()
    });
    let done = made.and_then(|()| fs::rename(&part, dir.join(name))).and_then(|()| File::open(dir)?.sync_all());
    done.map_err(|e| {
        // What is left of it takes room, and a second try would find it in its way.
        let _ = fs::remove_file(&part);
        said(&part, &e)
    })
}

/// Each field: how long its name is, in one byte, the name, how long the value is, in four, the
/// value.
fn packed(fields: &BTreeMap<String, SecretValue>) -> Result<Vec<u8>, String> {
    let mut out = Vec::new();
    for (name, value) in fields {
        let value = value.expose();
        out.push(u8::try_from(name.len()).map_err(|_| "a field's name is too long")?);
        out.extend_from_slice(name.as_bytes());
        out.extend_from_slice(&u32::try_from(value.len()).map_err(|_| "a field's value is too long")?.to_le_bytes());
        out.extend_from_slice(value);
    }
    Ok(out)
}

fn unpacked(mut packed: &[u8]) -> Option<BTreeMap<String, SecretValue>> {
    let mut out = BTreeMap::new();
    while let Some((long, rest)) = packed.split_first() {
        let (name, rest) = rest.split_at_checked(usize::from(*long))?;
        let (long, rest) = rest.split_first_chunk::<4>()?;
        let (value, rest) = rest.split_at_checked(u32::from_le_bytes(*long) as usize)?;
        out.insert(String::from_utf8(name.to_vec()).ok()?, SecretValue::new(value.to_vec()));
        packed = rest;
    }
    Some(out)
}

impl Folder {
    /// Opens the folder, or makes it. What was being written when a process was killed goes.
    pub fn open(dir: Option<&Path>, key: SealKey) -> Result<Folder, String> {
        let mut held = Held::default();
        if let Some(dir) = dir {
            if !check(dir, &key)? {
                DirBuilder::new().mode(0o700).recursive(true).create(dir).map_err(|e| said(dir, &e))?;
                write(dir, KEY, &key.seal(KEY.as_bytes(), KNOWN.to_vec()).map_err(|e| e.to_string())?)?;
                let above = dir.parent().filter(|p| !p.as_os_str().is_empty()).unwrap_or(Path::new("."));
                File::open(above).and_then(|d| d.sync_all()).map_err(|e| said(above, &e))?;
            }
            for file in fs::read_dir(dir).map_err(|e| said(dir, &e))? {
                let file = file.map_err(|e| said(dir, &e))?;
                let text = file.file_name().to_string_lossy().into_owned();
                if text.ends_with(PART) {
                    fs::remove_file(file.path()).map_err(|e| said(&file.path(), &e))?;
                } else if let Some((tenant, secret, version)) = parsed(&text) {
                    held.add(tenant, secret, version, file.metadata().map_err(|e| said(&file.path(), &e))?.len(), Vec::new());
                }
            }
        }
        Ok(Folder { key, dir: dir.map(Path::to_owned), held: Mutex::new(held) })
    }

    pub fn key(&self) -> &SealKey {
        &self.key
    }

    fn held(&self) -> MutexGuard<'_, Held> {
        self.held.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// How many versions have a value, and how many of those the store does not name.
    pub fn count(&self) -> (usize, usize) {
        let held = self.held();
        let with = held.versions.values().filter(|v| v.bytes > 0);
        with.fold((0, 0), |(all, unknown), v| (all + 1, unknown + usize::from(!v.recorded)))
    }

    /// Seals a version for good, or keeps nothing of it. One turn runs at a time, so no other
    /// version is being kept; what is read meanwhile does not wait for the disk.
    pub fn keep(&self, made: &Made, fields: &BTreeMap<String, SecretValue>) -> Result<(), String> {
        let &Made { tenant, secret, version, again, .. } = made;
        let name = name(tenant, secret, version);
        // The number that `unwritten` left with nothing in it may have the same values again.
        if self.held().of(secret).next_back().is_some_and(|(n, v)| n > version || n == version && !(again && v.bytes == 0)) {
            return Err(format!("version {version} is not above every version held"));
        }
        let mut sealed = self.key.seal(name.as_bytes(), packed(fields)?).map_err(|e| e.to_string())?;
        sealed.insert(0, FORM);
        let bytes = sealed.len() as u64;
        let (done, here) = match &self.dir {
            Some(dir) => (write(dir, &name, &sealed), Vec::new()),
            None => (Ok(()), sealed),
        };
        if let Err(e) = done {
            // One whose name was not synced may be there after all.
            if let Some(there) = self.dir.as_ref().and_then(|d| fs::metadata(d.join(&name)).ok()) {
                self.held().add(tenant, secret, version, there.len(), Vec::new());
                let _ = self.unwritten(made);
            }
            return Err(e);
        }
        let mut held = self.held();
        held.add(tenant, secret, version, bytes, here);
        // A number below it that was kept with no value is needed no more, and does no harm.
        let marks: Vec<u64> = held.of(secret).filter(|(n, v)| *n < version && v.bytes == 0).map(|(n, _)| n).collect();
        for n in marks {
            let _ = self.unlink(&mut held, secret, n);
        }
        Ok(())
    }

    /// The values of a version.
    pub fn values(&self, secret: Id, version: u64) -> Result<BTreeMap<String, SecretValue>, NoValue> {
        let (name, here) = match self.held().versions.get(&(secret, version)) {
            Some(v) if v.bytes > 0 => (name(v.tenant, secret, version), v.here.clone()),
            Some(_) | None => return Err(NoValue::Missing),
        };
        let sealed = match &self.dir {
            Some(dir) => match fs::read(dir.join(&name)) {
                Ok(s) => s,
                Err(e) if e.kind() == ErrorKind::NotFound => return Err(NoValue::Missing),
                Err(e) => return Err(NoValue::Failed(said(&dir.join(&name), &e))),
            },
            None => here,
        };
        let open = sealed.strip_prefix(&[FORM]).and_then(|s| self.key.open(name.as_bytes(), s)).and_then(|p| unpacked(&p));
        open.ok_or_else(|| NoValue::Failed(format!("{name} does not open: it was changed since it was sealed")))
    }

    /// Whether a version that the store names is here and opens. A file that was put back since the
    /// folder was opened is found.
    pub fn opens(&self, tenant: Id, secret: Id, version: u64) -> Result<(), NoValue> {
        // Under the lock, or one that is being removed would be taken for one that was put back.
        let mut held = self.held();
        let there = self.dir.as_ref().and_then(|d| fs::metadata(d.join(name(tenant, secret, version))).ok()).map_or(0, |m| m.len());
        if there > 0 && held.versions.get(&(secret, version)).is_none_or(|v| v.bytes == 0) {
            held.add(tenant, secret, version, there, Vec::new());
        }
        held.recorded(secret, version);
        drop(held);
        let opened = self.values(secret, version).map(drop);
        if let (Err(_), Some(v)) = (&opened, self.held().versions.get_mut(&(secret, version))) {
            // Else a plan would go on by what the fields of a value that is lost were like.
            v.fields = None;
        }
        opened
    }

    fn unlink(&self, held: &mut Held, secret: Id, version: u64) -> Result<(), String> {
        let Some(v) = held.versions.get(&(secret, version)) else { return Ok(()) };
        if let Some(dir) = &self.dir {
            let path = dir.join(name(v.tenant, secret, version));
            match fs::remove_file(&path) {
                Err(e) if e.kind() != ErrorKind::NotFound => return Err(said(&path, &e)),
                Ok(()) | Err(_) => {}
            }
        }
        held.take(secret, version);
        Ok(())
    }
}

impl Held {
    fn of(&self, secret: Id) -> impl DoubleEndedIterator<Item = (u64, &Version)> {
        self.versions.range((secret, 0)..=(secret, u64::MAX)).map(|((_, n), v)| (*n, v))
    }

    fn highest(&self, secret: Id) -> u64 {
        self.of(secret).next_back().map_or(0, |(n, _)| n)
    }

    fn add(&mut self, tenant: Id, secret: Id, version: u64, bytes: u64, here: Vec<u8>) {
        self.take(secret, version);
        self.versions.insert((secret, version), Version { tenant, bytes, recorded: false, here, fields: None });
    }

    fn take(&mut self, secret: Id, version: u64) {
        let Some(v) = self.versions.remove(&(secret, version)) else { return };
        if let Some(n) = self.tenants.get_mut(&v.tenant).filter(|_| v.recorded) {
            *n -= v.bytes;
        }
    }

    fn recorded(&mut self, secret: Id, version: u64) {
        if let Some(v) = self.versions.get_mut(&(secret, version)).filter(|v| !v.recorded) {
            v.recorded = true;
            *self.tenants.entry(v.tenant).or_default() += v.bytes;
        }
    }
}

impl Vault for Folder {
    fn highest(&self, secret: Id) -> u64 {
        self.held().highest(secret)
    }

    fn fields(&self, secret: Id, version: u64) -> Option<Arc<[Field]>> {
        if let Some(fields) = self.held().versions.get(&(secret, version))?.fields.clone() {
            return Some(fields);
        }
        let values = self.values(secret, version).ok()?;
        let fields: Arc<[Field]> = values.iter().map(|(name, v)| Field::of(name, v.expose())).collect();
        self.held().versions.get_mut(&(secret, version))?.fields = Some(Arc::clone(&fields));
        Some(fields)
    }

    fn bytes(&self, tenant: Id) -> u64 {
        self.held().tenants.get(&tenant).copied().unwrap_or(0)
    }

    fn versions(&self) -> Vec<(Id, u64)> {
        self.held().versions.keys().copied().collect()
    }

    fn recorded(&self, secret: Id, version: u64) {
        self.held().recorded(secret, version);
    }

    fn remove(&self, secret: Id, version: Option<u64>) -> Result<(), String> {
        let mut held = self.held();
        let highest = held.highest(secret);
        let going: Vec<(u64, Id, u64)> = held.of(secret).filter(|(n, _)| version.is_none_or(|v| v == *n)).map(|(n, v)| (n, v.tenant, v.bytes)).collect();
        for (n, tenant, bytes) in going {
            if n < highest {
                self.unlink(&mut held, secret, n)?;
            } else if bytes > 0 {
                if let Some(dir) = &self.dir {
                    write(dir, &name(tenant, secret, n), &[])?;
                }
                held.add(tenant, secret, n, 0, Vec::new());
            }
        }
        match &self.dir {
            Some(dir) => File::open(dir).and_then(|d| d.sync_all()).map_err(|e| said(dir, &e)),
            None => Ok(()),
        }
    }

    fn unwritten(&self, made: &Made) -> Result<(), String> {
        if made.before > 0 {
            return self.remove(made.secret, Some(made.version));
        }
        self.unlink(&mut self.held(), made.secret, made.version)?;
        self.dir.as_ref().map_or(Ok(()), |dir| File::open(dir).and_then(|d| d.sync_all()).map_err(|e| said(dir, &e)))
    }

    fn make<'a>(&'a self, made: &'a Made, own: &'a Own, by: &'a str) -> Sealing<'a> {
        Box::pin(async move {
            let value = match own.make {
                Make::SigningKey => ng_crypto::signing_key(),
                Make::Bytes32 => ng_crypto::random::<32>().map(|b| b.to_vec()),
            };
            let value = SecretValue::new(value.map_err(|e| e.to_string())?);
            let mut fields = BTreeMap::from([(own.field.clone(), value)]);
            let marked = [by.as_bytes(), &[0], own.name.as_bytes(), &[0], &packed(&fields)?].concat();
            fields.insert(MARK.to_owned(), SecretValue::new(self.key.mark(&marked).to_vec()));
            tokio::task::block_in_place(|| self.keep(made, &fields))
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ng_crypto::RootKey;

    const A: Id = Id([1; 16]);
    const DB: Id = Id([2; 16]);
    const WEB: Id = Id([3; 16]);

    fn seal(key: &str) -> SealKey {
        SealKey::new(&RootKey::parse(&key.repeat(32)).expect("a root key")).expect("a key")
    }

    fn one(value: &str) -> BTreeMap<String, SecretValue> {
        BTreeMap::from([("password".to_owned(), SecretValue::new(value.as_bytes().to_vec()))])
    }

    fn made(secret: Id, version: u64) -> Made {
        Made { tenant: A, secret, version, before: version - 1, carried: Vec::new(), again: false }
    }

    fn list(dir: &Path) -> Vec<String> {
        let mut all: Vec<String> = fs::read_dir(dir).expect("the folder").map(|f| f.expect("a file").file_name().to_string_lossy().into_owned()).collect();
        all.sort();
        all
    }

    /// A folder that is not there yet, and goes when the test ends.
    struct Temporary(PathBuf);

    impl Temporary {
        fn new(name: &str) -> Temporary {
            Temporary(std::env::temp_dir().join(format!("ng-secrets-{name}-{}", std::process::id())))
        }
    }

    impl Drop for Temporary {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn a_value_opens_only_as_the_version_it_was_sealed_for() {
        let dir = Temporary::new("opens");
        let dir = dir.0.as_path();
        assert_eq!(check(dir, &seal("5a")), Ok(false));
        assert!(!dir.exists(), "asking writes nothing");
        let f = Folder::open(Some(dir), seal("5a")).expect("a folder");
        f.keep(&made(DB, 1), &one("first")).expect("kept");
        f.keep(&made(DB, 2), &one("second")).expect("kept");
        fs::write(dir.join("half.part"), "x").expect("a file");
        drop(f);

        let before = list(dir);
        assert!(check(dir, &seal("5b")).is_err() && Folder::open(Some(dir), seal("5b")).is_err());
        assert_eq!(list(dir), before, "another cluster's key writes nothing");
        let f = Folder::open(Some(dir), seal("5a")).expect("the folder again");
        assert!(!dir.join("half.part").exists());
        assert_eq!((f.values(DB, 1), f.values(DB, 2)), (Ok(one("first")), Ok(one("second"))));
        assert_eq!(f.values(WEB, 1), Err(NoValue::Missing));
        assert_eq!((f.fields(DB, 1).expect("fields")[0].bytes, f.count()), (5, (2, 2)));

        fs::copy(dir.join(name(A, DB, 1)), dir.join(name(A, DB, 2))).expect("a copy");
        assert!(matches!(f.values(DB, 2), Err(NoValue::Failed(_))), "a version under another's name");
        fs::copy(dir.join(name(A, DB, 1)), dir.join(name(A, WEB, 1))).expect("a copy");
        let mut sealed = fs::read(dir.join(name(A, DB, 1))).expect("a file");
        *sealed.last_mut().expect("a byte") ^= 1;
        fs::write(dir.join(name(A, DB, 1)), sealed).expect("a file");
        let f = Folder::open(Some(dir), seal("5a")).expect("the folder again");
        assert!(matches!(f.values(WEB, 1), Err(NoValue::Failed(_))), "a secret under another's name");
        assert!(matches!(f.values(DB, 1), Err(NoValue::Failed(_))), "a byte changed");
        assert!(f.fields(DB, 1).is_none());

        fs::remove_file(dir.join(KEY)).expect("removed");
        assert!(Folder::open(Some(dir), seal("5a")).is_err(), "values and nothing to tell whose");
    }

    #[test]
    fn a_number_is_never_given_twice() {
        let temporary = Temporary::new("numbers");
        for dir in [None, Some(temporary.0.as_path())] {
            let mut f = Folder::open(dir, seal("5a")).expect("a folder");
            // Where there is a folder, each step is seen by a process that starts after it.
            let again = |f: Folder| if dir.is_some() { Folder::open(dir, seal("5a")).expect("the folder again") } else { f };
            for n in 1..=3 {
                f.keep(&made(DB, n), &one("v")).expect("kept");
            }
            f = again(f);
            assert_eq!(f.bytes(A), 0, "versions that the store does not name yet");
            for n in 1..=3 {
                f.recorded(DB, n);
                f.recorded(DB, n);
            }
            let took = f.bytes(A);
            f.remove(DB, Some(1)).expect("removed");
            assert_eq!((f.bytes(A), f.highest(DB)), (took / 3 * 2, 3));
            f.remove(DB, Some(3)).expect("removed");
            f = again(f);
            assert_eq!((f.values(DB, 3), f.highest(DB), f.count().0), (Err(NoValue::Missing), 3, 1));
            assert!(f.keep(&made(DB, 3), &one("another")).is_err(), "the number of a value that is gone");
            f.keep(&made(DB, 4), &one("next")).expect("kept");
            f = again(f);
            f.recorded(DB, 4);
            assert_eq!(f.versions(), [(DB, 2), (DB, 4)]);
            f.remove(DB, None).expect("removed");
            f.remove(DB, None).expect("and once more, as after a kill");
            f = again(f);
            assert_eq!((f.versions(), f.bytes(A), f.highest(DB)), (vec![(DB, 4)], 0, 4));
        }
    }
}
