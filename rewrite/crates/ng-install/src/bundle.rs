//! A bundle: which files it has, that each is the one that its sums name, who signed the sums, and
//! where each goes. Nothing of it is started or copied before all of it was read, and what is copied
//! is what was read.

use crate::files::{BUNDLES, RUNTIMES, UNITS, folder, put};
use crate::{Missing, hex};
use ng_model::raise::{BUNDLE, Bundle as Is};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

const SUMS: &str = "SHA256SUMS";
const SIGNATURE: &str = "SHA256SUMS.sig";
/// What an instance runs in. It has a folder of its own, by what is in it, and stays there for as long
/// as something runs in it.
const RUNTIME: [&str; 5] = ["gvisor-bin/gvisor-proc-umounter", "gvisor-bin/gvisor-sentry-prewarmer", "gvisor-bin/gvisor_sentry", "ng-super", "runsc"];
const PROGRAMS: [&str; 7] = ["ngd", "ng-agent", "ng-fetch", "ng-edge", "nextgen", "mkfs.erofs", "restic"];
pub const SERVER: &str = "nextgen-server.service";
pub const AGENT: &str = "nextgen-agent.service";
pub const DRAIN: &str = "nextgen-drain.service";

/// Read, and held against its sums.
pub struct Bundle {
    pub is: Is,
    files: BTreeMap<String, Vec<u8>>,
    /// Why it cannot be said that it is one of ours.
    pub unsigned: Option<String>,
}

/// The folder of a bundle that is on this machine.
pub fn home(bundle: u32) -> PathBuf {
    Path::new(BUNDLES).join(bundle.to_string())
}

/// Which bundle a folder of programs is of. None: it cannot be told, or there is none.
pub fn of(folder: impl AsRef<Path>) -> Option<Is> {
    serde_json::from_slice(&fs::read(folder.as_ref().join(BUNDLE)).ok()?).ok()
}

/// The runtime's name: the SHA-256 over the lines of its files in the sums, in the order of their names.
fn runtime(sums: &BTreeMap<&str, &str>) -> String {
    let lines: String = RUNTIME.iter().filter_map(|name| Some(format!("{}  {name}\n", sums.get(name)?))).collect();
    hex(&ng_crypto::sha256(lines.as_bytes()))
}

impl Bundle {
    /// Of a folder where it was unpacked, or of the one that it has on this machine.
    pub fn open(folder: &Path) -> Result<Bundle, Vec<Missing>> {
        let again = || "unpack the bundle again; if it is refused then too, fetch it again".to_owned();
        let one = |what: String, fix: &str| vec![Missing { what, fix: fix.to_owned() }];
        let read = fs::read(folder.join(SUMS)).map_err(|e| one(format!("{} cannot be read: {e}", folder.join(SUMS).display()), "name the folder that the bundle was unpacked in; `join` is given with the `nextgen` of that folder"))?;
        let signature = fs::read(folder.join(SIGNATURE)).map_err(|e| format!("{SIGNATURE} cannot be read: {e}"));
        let unsigned = signature.as_ref().map_or_else(|e| Some(e.clone()), |s| ng_crypto::released(&read, s).err().map(|e| e.to_string()));
        let text = String::from_utf8_lossy(&read).into_owned();
        let sums: BTreeMap<&str, &str> = text.lines().filter_map(|l| l.split_once("  ")).map(|(sum, name)| (name, sum)).collect();
        // On a machine the runtime is not in the bundle's own folder.
        let apart = Path::new(RUNTIMES).join(runtime(&sums));
        let at = |name: &str| if RUNTIME.contains(&name) && !folder.join(name).exists() { apart.join(name) } else { folder.join(name) };
        let (mut files, mut wrong) = (BTreeMap::new(), Vec::new());
        for name in PROGRAMS.into_iter().chain(RUNTIME).chain([SERVER, AGENT, DRAIN, BUNDLE]) {
            let mut not = |why: &str| wrong.push(Missing { what: format!("{name} in the bundle {why}"), fix: again() });
            match (fs::read(at(name)), sums.get(name)) {
                (Err(e), _) => not(&format!("cannot be read: {e}")),
                (Ok(_), None) => not(&format!("is not in {SUMS}")),
                (Ok(bytes), Some(sum)) if hex(&ng_crypto::sha256(&bytes)) != **sum => not(&format!("is not the file that {SUMS} names")),
                (Ok(bytes), Some(_)) => drop(files.insert(name.to_owned(), bytes)),
            }
        }
        if !wrong.is_empty() {
            return Err(wrong);
        }
        let is: Is = serde_json::from_slice(&files[BUNDLE]).map_err(|e| one(format!("{BUNDLE} in the bundle cannot be read: {e}"), &again()))?;
        let arch = if cfg!(target_arch = "x86_64") { "amd64" } else { "arm64" };
        if is.arch != arch {
            return Err(one(format!("the bundle is for {}, and this machine is {arch}", is.arch), &format!("fetch the one for {arch}")));
        }
        if is.runtime != runtime(&sums) {
            return Err(one(format!("{BUNDLE} in the bundle names another runtime than the one that is in it"), &again()));
        }
        files.insert(SUMS.to_owned(), read);
        files.extend(signature.ok().map(|s| (SIGNATURE.to_owned(), s)));
        Ok(Bundle { is, files, unsigned })
    }

    /// Whether it may be used, and how that is known. `unsigned`: nobody need have signed it.
    pub fn taken(&self, unsigned: bool) -> Result<String, Vec<Missing>> {
        match &self.unsigned {
            None => Ok(format!("bundle {}, by its sums and its signature", self.is.bundle)),
            Some(_) if unsigned => Ok(format!("bundle {}, by its sums; nobody signed it", self.is.bundle)),
            Some(why) => Err(vec![Missing { what: format!("whose the bundle is cannot be told: {why}"), fix: "fetch it again; one that you built yourself is taken with --unsigned".to_owned() }]),
        }
    }

    /// Whether this file is its command line.
    pub fn has(&self, command: &str) -> bool {
        fs::read(command).is_ok_and(|there| there == self.files["nextgen"])
    }

    /// Whether another bundle with the same number is on this machine.
    pub fn has_another_here(&self) -> bool {
        fs::read(home(self.is.bundle).join(SUMS)).is_ok_and(|there| there != self.files[SUMS])
    }

    pub fn runtime(&self) -> PathBuf {
        Path::new(RUNTIMES).join(&self.is.runtime)
    }

    /// Puts it on this machine, in its own two folders, and starts nothing. What a run left that was
    /// cut off is written again. How many files are new.
    pub fn put(&self) -> Result<usize, String> {
        let own = home(self.is.bundle);
        for new in [&own, &self.runtime().join("gvisor-bin")] {
            folder(&new.display().to_string())?;
        }
        let mut new = 0;
        // The sums last: with them the folder is whole.
        for (name, bytes) in self.files.iter().filter(|(name, _)| *name != SUMS).chain([(&SUMS.to_owned(), &self.files[SUMS])]) {
            let to = if RUNTIME.contains(&name.as_str()) { self.runtime().join(name) } else { own.join(name) };
            if !fs::read(&to).is_ok_and(|there| there == *bytes) {
                let runs = PROGRAMS.contains(&name.as_str()) || RUNTIME.contains(&name.as_str());
                put(&to, bytes, if runs { 0o755 } else { 0o644 }, None)?;
                new += 1;
            }
        }
        Ok(new)
    }
}

/// Puts these units of a bundle that is here into the system's folder. Where one is there that is not
/// the bundle's, nor the one of the bundle before it, a person changed it, and it stays: those are the
/// answer.
pub fn put_units(names: &[&str], new: u32, before: Option<u32>) -> Result<Vec<String>, String> {
    let kept = kept_units(names, new, before)?;
    for name in names {
        let to = Path::new(UNITS).join(name);
        let unit = fs::read(home(new).join(name)).map_err(|e| format!("{name} of bundle {new}: {e}"))?;
        if !kept.contains(&to.display().to_string()) && !fs::read(&to).is_ok_and(|there| there == unit) {
            put(&to, &unit, 0o644, None)?;
        }
    }
    Ok(kept)
}

/// The units among these that a person changed.
pub fn kept_units(names: &[&str], new: u32, before: Option<u32>) -> Result<Vec<String>, String> {
    let mut kept = Vec::new();
    for name in names {
        let there = match fs::read(Path::new(UNITS).join(name)) {
            Ok(there) => there,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
            Err(e) => return Err(format!("{UNITS}/{name}: {e}")),
        };
        if ![Some(new), before].into_iter().flatten().any(|b| fs::read(home(b).join(name)).is_ok_and(|unit| unit == there)) {
            kept.push(format!("{UNITS}/{name}"));
        }
    }
    Ok(kept)
}
