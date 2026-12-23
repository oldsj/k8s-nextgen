//! The secrets of this node's instances: what the set in force has, and a copy in the filesystem in
//! memory (`Dirs::private`), so that an agent that starts with no control plane has them too. A
//! restart of the machine takes both. No value is printed: `Secret` writes none in its `Debug`.

use ng_model::Id;
use ng_nodeproto::v1::{Fault, Instance, Reason, SecretField, SecretTo, SecretVersion, User};
use ng_nodeproto::bounded::UpTo;
use ng_sandbox::{Dirs, Mount, Sealed};
use std::collections::btree_map::Entry;
use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

type Key = (Id, u64);
type All = BTreeMap<Key, Arc<SecretVersion>>;

pub struct Secrets {
    folder: PathBuf,
    all: Mutex<All>,
}

fn file(folder: &Path, (secret, version): Key) -> PathBuf {
    let secret: String = secret.0.iter().map(|b| format!("{b:02x}")).collect();
    folder.join(format!("{secret}.{version}"))
}

impl Secrets {
    pub fn new(dirs: &Dirs) -> io::Result<Secrets> {
        let folder = dirs.private().join("v");
        fs::DirBuilder::new().recursive(true).mode(0o700).create(&folder)?;
        let mut all = All::new();
        for entry in fs::read_dir(&folder)? {
            let path = entry?.path();
            // One that was being written when the agent ended is not whole.
            match serde_json::from_slice::<SecretVersion>(&fs::read(&path)?) {
                Ok(s) => drop(all.insert((s.secret, s.version), Arc::new(s))),
                Err(_) => fs::remove_file(&path)?,
            }
        }
        Ok(Secrets { folder, all: Mutex::new(all) })
    }

    fn lock(&self) -> MutexGuard<'_, All> {
        self.all.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Those of a new set, in place of all there were.
    pub fn set<'a>(&self, new: impl Iterator<Item = &'a SecretVersion>) -> io::Result<()> {
        let mut all = self.lock();
        let mut keep = BTreeSet::new();
        for s in new {
            let key = (s.secret, s.version);
            keep.insert(key);
            // A version's values never change.
            if let Entry::Vacant(place) = all.entry(key) {
                let path = file(&self.folder, key);
                let _ = fs::remove_file(&path);
                OpenOptions::new().write(true).create_new(true).mode(0o600).open(&path)?.write_all(&serde_json::to_vec(s)?)?;
                place.insert(Arc::new(s.clone()));
            }
        }
        let gone: Vec<Key> = all.keys().filter(|k| !keep.contains(k)).copied().collect();
        for key in gone {
            fs::remove_file(file(&self.folder, key))?;
            all.remove(&key);
        }
        Ok(())
    }

    /// What an instance reads, as mounts and as variables. `user` is the one it starts as.
    pub fn of(&self, i: &Instance, user: User) -> Result<(Vec<Mount>, Vec<SecretField>), Fault> {
        let (mut mounts, mut variables) = (Vec::new(), Vec::new());
        let all = self.lock();
        for at in &i.secrets {
            let missing = |why: &str| {
                let reason = Reason::SecretMissing { secret: at.secret, version: at.version };
                Fault { reason, detail: Some(ng_nodeproto::bounded::Detail::new(why)) }
            };
            let version = all.get(&(at.secret, at.version)).ok_or_else(|| missing("this node has not been sent it"))?;
            let field = match &at.field {
                None => None,
                Some(name) => Some(version.fields.iter().find(|f| f.name == *name).ok_or_else(|| missing(&format!("it has no field {name:?}")))?),
            };
            match (&at.to, field) {
                (SecretTo::File { path, mode, owner }, field) => mounts.push(Mount::Secret {
                    what: field.map_or_else(|| Sealed::Whole(version.fields.clone()), |f| Sealed::Field(f.value.clone())),
                    to: path.clone(),
                    owner: owned(*owner, user),
                    mode: mode.get(),
                }),
                (SecretTo::Variable(name), Some(f)) => variables.push(SecretField { name: name.clone(), value: f.value.clone() }),
                (SecretTo::Variable(name), None) => {
                    return Err(Fault::internal(&format!("the variable {name:?} is to be a whole secret, and can hold one field")));
                }
            }
        }
        Ok((mounts, variables))
    }
}

/// A file's owner: the one declared or the user the instance starts as, with that user's group.
pub fn owned(owner: Option<UpTo<{ ng_nodeproto::v1::MAX_USER }>>, user: User) -> User {
    User { uid: owner.unwrap_or(user.uid), gid: user.gid }
}
