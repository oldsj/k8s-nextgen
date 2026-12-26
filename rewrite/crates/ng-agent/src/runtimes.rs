//! Which bundle this agent is of, and the runtimes on the machine: each `runsc` with its helpers and
//! its `ng-super`, in a folder that is named by what is in it (ADR 0020). An instance has the one that
//! it was started with to its end, so there are two for a while after a raise.

use ng_crypto::Sha256;
use ng_model::Hash;
use ng_model::raise::{BUNDLE, Bundle, Raise};
use ng_sandbox::Dirs;
use std::collections::BTreeMap;
use std::fs::{self, File};
use std::io::{ErrorKind, Read};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};

/// Of the folder of a bundle's programs, that of all runtimes.
const RUNTIMES: &str = "../../r";
/// Beside the node's state, the file of a raise that is open.
const RAISE: &str = "raise.json";

fn bundle(programs: &Path) -> Result<Option<Bundle>, String> {
    let file = programs.join(BUNDLE);
    match fs::read(&file) {
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
        Err(e) => Err(format!("{}: {e}", file.display())),
        Ok(text) => serde_json::from_slice(&text).map(Some).map_err(|e| format!("{}: {e}", file.display())),
    }
}

/// The number of the bundle that these programs came in. 0: they lie in a folder of no bundle.
pub fn number(dirs: &Dirs) -> u32 {
    bundle(&dirs.programs).ok().flatten().map_or(0, |b| b.bundle)
}

/// The folders as they are now: a link that moves while this agent runs is the next one's. Programs of no
/// bundle have their runtime beside them.
pub fn dirs(state: PathBuf, run: PathBuf, programs: &Path) -> Result<Dirs, String> {
    let real = |p: &Path| fs::canonicalize(p).map_err(|e| format!("{}: {e}", p.display()));
    let programs = real(programs)?;
    let runtime = match bundle(&programs)? {
        Some(b) => real(&programs.join(RUNTIMES).join(b.runtime))?,
        None => programs.clone(),
    };
    Ok(Dirs { state, run, programs, runtime })
}

/// Removes each runtime that is neither this agent's, nor that of anything with a record, nor one that a
/// raise needs. If one record cannot be read, all stay: it may name any.
pub fn sweep(dirs: &Dirs) {
    if let Err(e) = try_sweep(dirs) {
        eprintln!("ng-agent: no runtime is removed: {e}");
    }
}

fn try_sweep(dirs: &Dirs) -> Result<(), String> {
    let all = dirs.programs.join(RUNTIMES);
    if dirs.runtime.parent() != fs::canonicalize(&all).ok().as_deref() {
        return Ok(());
    }
    let words = |e: std::io::Error| format!("{}: {e}", all.display());
    // Before the raise's file is read: whoever raises writes there first what it is about to put here.
    let there = fs::read_dir(&all).and_then(|all| all.map(|e| fs::canonicalize(e?.path())).collect::<std::io::Result<Vec<_>>>()).map_err(words)?;
    let others: Vec<PathBuf> = there.into_iter().filter(|r| *r != dirs.runtime).collect();
    if others.is_empty() {
        return Ok(());
    }
    let file = dirs.state.with_file_name(RAISE);
    let raise = match fs::read(&file) {
        Err(e) if e.kind() == ErrorKind::NotFound => Vec::new(),
        Err(e) => return Err(format!("{}: {e}", file.display())),
        Ok(text) => serde_json::from_slice::<Raise>(&text).map_err(|e| format!("{}: {e}", file.display()))?.runtimes,
    };
    let used = ng_sandbox::runtimes(dirs).map_err(|e| format!("{e:?}"))?;
    for r in others {
        if !used.contains(&r) && !raise.iter().any(|name| r.ends_with(name)) {
            fs::remove_dir_all(&r).map_err(|e| format!("{}: {e}", r.display()))?;
            eprintln!("ng-agent: the runtime {} is removed: nothing runs in it", r.display());
        }
    }
    Ok(())
}

/// Which `runsc` a runtime has: the SHA-256 of it. Read once.
pub fn of(runtime: &Path) -> std::io::Result<Hash> {
    static KNOWN: Mutex<BTreeMap<PathBuf, Hash>> = Mutex::new(BTreeMap::new());
    let mut known = KNOWN.lock().unwrap_or_else(PoisonError::into_inner);
    if let Some(hash) = known.get(runtime) {
        return Ok(*hash);
    }
    let hash = sum(File::open(runtime.join("runsc"))?)?;
    known.insert(runtime.to_owned(), hash);
    Ok(hash)
}

/// The SHA-256 of a file, a part of it in memory at a time.
fn sum(mut file: File) -> std::io::Result<Hash> {
    let (mut sum, mut part) = (Sha256::default(), vec![0; 64 << 10]);
    loop {
        match file.read(&mut part)? {
            0 => return Ok(Hash(sum.finish())),
            n => sum.update(&part[..n]),
        }
    }
}
