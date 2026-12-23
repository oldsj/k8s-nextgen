//! The secrets of this node's instances: what the set in force has, and a copy in the filesystem in
//! memory (`Dirs::private`), so that an agent that starts with no control plane has them too. A
//! restart of the machine takes both. No value is printed: `Secret` writes none in its `Debug`.

use ng_model::Id;
use ng_nodeproto::bounded::{Detail, UpTo};
use ng_nodeproto::local::Login;
use ng_nodeproto::v1::{Fault, Instance, Reason, RegistryLogin, SecretField, SecretTo, SecretVersion, User};
use ng_sandbox::{Dirs, Mount, SECRETS, Sealed, What};
use std::collections::BTreeMap;
use std::fs::{self, OpenOptions};
use std::io::{self, ErrorKind, Write};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

/// How long after a copy that failed it is tried again.
const COPY_AGAIN: Duration = Duration::from_secs(5);

type Key = (Id, u64);

pub struct Secrets {
    folder: PathBuf,
    all: Mutex<All>,
}

#[derive(Default)]
struct All {
    held: BTreeMap<Key, Arc<SecretVersion>>,
    /// When to try again to make the folder hold each of them and nothing else. None: it does.
    again: Option<Instant>,
}

fn name((secret, version): Key) -> String {
    let secret: String = secret.0.iter().map(|b| format!("{b:02x}")).collect();
    format!("{secret}.{version}")
}

fn missing(secret: Id, version: u64, why: &str) -> Fault {
    Fault { reason: Reason::SecretMissing { secret, version }, detail: Some(Detail::new(why)) }
}

impl Secrets {
    pub fn new(dirs: &Dirs) -> io::Result<Secrets> {
        let folder = dirs.private().join("v");
        fs::DirBuilder::new().recursive(true).mode(0o700).create(&folder)?;
        let mut held = BTreeMap::new();
        for entry in fs::read_dir(&folder)? {
            let path = entry?.path();
            // One that was being written when the agent ended is not whole.
            match serde_json::from_slice::<SecretVersion>(&fs::read(&path)?) {
                Ok(s) => drop(held.insert((s.secret, s.version), Arc::new(s))),
                Err(_) => fs::remove_file(&path)?,
            }
        }
        Ok(Secrets { folder, all: Mutex::new(All { held, again: None }) })
    }

    fn lock(&self) -> MutexGuard<'_, All> {
        self.all.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Those of a new set, in place of all there were. Each is there for its instances from now on,
    /// whether its copy could be written or not.
    pub fn set<'a>(&self, new: impl Iterator<Item = &'a SecretVersion>) {
        let mut all = self.lock();
        let mut before = std::mem::take(&mut all.held);
        // A version's values never change.
        all.held = new.map(|s| ((s.secret, s.version), before.remove(&(s.secret, s.version)).unwrap_or_else(|| Arc::new(s.clone())))).collect();
        self.copy(&mut all);
    }

    /// Writes the copies that could not be written before.
    pub fn copy_again(&self) {
        let mut all = self.lock();
        if all.again.is_some_and(|at| at <= Instant::now()) {
            self.copy(&mut all);
        }
    }

    /// Makes the folder hold what the set has: what is gone goes first, for its room, and one that
    /// fails keeps no other from being written.
    fn copy(&self, all: &mut All) {
        let mut wrong = None;
        let mut there = Vec::new();
        match fs::read_dir(&self.folder).and_then(Iterator::collect::<io::Result<Vec<_>>>) {
            Ok(files) => there.extend(files.iter().map(|f| f.file_name().to_string_lossy().into_owned())),
            Err(e) => wrong = Some(e),
        }
        let wanted: BTreeMap<String, &Arc<SecretVersion>> = all.held.iter().map(|(key, s)| (name(*key), s)).collect();
        for gone in there.iter().filter(|n| !wanted.contains_key(*n)) {
            wrong = fs::remove_file(self.folder.join(gone)).err().or(wrong);
        }
        for (name, s) in wanted.iter().filter(|(n, _)| !there.contains(n)) {
            wrong = self.write(name, s).err().or(wrong);
        }
        all.again = wrong.as_ref().map(|_| Instant::now() + COPY_AGAIN);
        if let Some(e) = wrong {
            eprintln!("ng-agent: the copy in memory of this node's secrets is not whole, and is tried again: {e}");
        }
    }

    fn write(&self, name: &str, s: &SecretVersion) -> io::Result<()> {
        let (path, part) = (self.folder.join(name), self.folder.join("new"));
        match fs::remove_file(&part) {
            Err(e) if e.kind() != ErrorKind::NotFound => return Err(e),
            Ok(()) | Err(_) => {}
        }
        let mut f = OpenOptions::new().write(true).create_new(true).mode(0o600).open(&part)?;
        let done = f.write_all(&serde_json::to_vec(s)?).and_then(|()| fs::rename(&part, path));
        done.inspect_err(|_| drop(fs::remove_file(&part)))
    }

    /// The login of a registry, with its password.
    pub fn login(&self, l: &RegistryLogin) -> Result<Login, Fault> {
        let all = self.lock();
        let not = |why: &str| missing(l.secret, l.version, why);
        let version = all.held.get(&(l.secret, l.version)).ok_or_else(|| not("this node has not been sent it"))?;
        let field = version.fields.iter().find(|f| f.name == l.field).ok_or_else(|| not(&format!("it has no field {:?}", l.field)))?;
        let password = ng_nodeproto::bounded::Secret::new(field.value.expose().to_vec()).ok_or_else(|| not("the registry's password is empty"))?;
        Ok(Login { user: l.user.clone(), password })
    }

    /// What an instance reads, as mounts and as variables. `user` is the one it starts as.
    pub fn of(&self, i: &Instance, user: User) -> Result<(Vec<Mount>, Vec<SecretField>), Fault> {
        let (mut files, mut variables) = (Vec::new(), Vec::new());
        let all = self.lock();
        for at in &i.secrets {
            let not = |why: &str| missing(at.secret, at.version, why);
            let version = all.held.get(&(at.secret, at.version)).ok_or_else(|| not("this node has not been sent it"))?;
            let field = match &at.field {
                None => None,
                Some(name) => Some(version.fields.iter().find(|f| f.name == *name).ok_or_else(|| not(&format!("it has no field {name:?}")))?),
            };
            match (&at.to, field) {
                (SecretTo::File { path, mode, owner }, field) => files.push(Sealed {
                    to: path.strip_prefix(SECRETS).and_then(|p| p.strip_prefix('/')).ok_or_else(|| Fault::internal(&format!("{path:?} is no path for a secret")))?.to_owned(),
                    what: field.map_or_else(|| What::Whole(version.fields.clone()), |f| What::Field(f.value.clone())),
                    owner: owned(*owner, user),
                    mode: mode.get(),
                }),
                (SecretTo::Variable(name), Some(f)) => variables.push(SecretField { name: name.clone(), value: f.value.clone() }),
                (SecretTo::Variable(name), None) => {
                    return Err(Fault::internal(&format!("the variable {name:?} is to be a whole secret, and can hold one field")));
                }
            }
        }
        Ok((if files.is_empty() { Vec::new() } else { vec![Mount::Secrets(files)] }, variables))
    }
}

/// A file's owner: the one declared or the user the instance starts as, with that user's group.
pub fn owned(owner: Option<UpTo<{ ng_nodeproto::v1::MAX_USER }>>, user: User) -> User {
    User { uid: owner.unwrap_or(user.uid), gid: user.gid }
}
