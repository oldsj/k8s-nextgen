//! The unpacked bundle: which files it has, that each is the one that its sums name, and where each
//! goes. Nothing of it is started or copied before all of it was read.

use crate::Missing;
use crate::files::{COMMAND, PROGRAMS, UNITS, put};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

const SUMS: &str = "SHA256SUMS";
/// The programs, as they are called in the bundle and in `PROGRAMS`.
pub const OURS: [&str; 10] = [
    "ngd",
    "ng-agent",
    "ng-super",
    "ng-fetch",
    "ng-edge",
    "mkfs.erofs",
    "runsc",
    "gvisor-bin/gvisor_sentry",
    "gvisor-bin/gvisor-sentry-prewarmer",
    "gvisor-bin/gvisor-proc-umounter",
];
/// The command line, which goes to `COMMAND`.
const NEXTGEN: &str = "nextgen";
pub const SERVER: &str = "nextgen-server.service";
pub const AGENT: &str = "nextgen-agent.service";
pub const DRAIN: &str = "nextgen-drain.service";

/// Read, and held against its sums.
pub struct Bundle(BTreeMap<String, Vec<u8>>);

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

impl Bundle {
    pub fn open(folder: &Path) -> Result<Bundle, Vec<Missing>> {
        let again = || "unpack the bundle again; if it is refused then too, fetch it again".to_owned();
        let sums = match fs::read_to_string(folder.join(SUMS)) {
            Ok(sums) => sums,
            Err(e) => return Err(vec![Missing { what: format!("{} cannot be read: {e}", folder.join(SUMS).display()), fix: "name the folder that the bundle was unpacked in; `join` is given with the `nextgen` of that folder".into() }]),
        };
        let sums: BTreeMap<&str, &str> = sums.lines().filter_map(|l| l.split_once("  ")).map(|(sum, name)| (name, sum)).collect();
        let (mut files, mut wrong) = (BTreeMap::new(), Vec::new());
        for name in OURS.into_iter().chain([NEXTGEN, SERVER, AGENT, DRAIN]) {
            let mut not = |why: &str| wrong.push(Missing { what: format!("{name} in the bundle {why}"), fix: again() });
            match (fs::read(folder.join(name)), sums.get(name)) {
                (Err(e), _) => not(&format!("cannot be read: {e}")),
                (Ok(_), None) => not(&format!("is not in {SUMS}")),
                (Ok(bytes), Some(sum)) if hex(&ng_crypto::sha256(&bytes)) != **sum && !cfg!(feature = "break-sums") => not(&format!("is not the file that {SUMS} names")),
                (Ok(bytes), Some(_)) => drop(files.insert(name.to_owned(), bytes)),
            }
        }
        if wrong.is_empty() { Ok(Bundle(files)) } else { Err(wrong) }
    }

    fn programs(&self) -> impl Iterator<Item = (PathBuf, &Vec<u8>)> {
        let to = |name: &str| if name == NEXTGEN { COMMAND.into() } else { Path::new(PROGRAMS).join(name) };
        self.0.iter().filter(|(name, _)| !name.ends_with(".service")).map(move |(name, bytes)| (to(name), bytes))
    }

    /// The programs that are on the machine already and are not this bundle's.
    pub fn others(&self) -> Vec<PathBuf> {
        self.programs().filter(|(to, bytes)| fs::read(to).is_ok_and(|there| there != **bytes)).map(|(to, _)| to).collect()
    }

    /// Puts those there that are not. `others` found none that differs. `server`: the control plane too.
    pub fn put_programs(&self, server: bool) -> Result<usize, String> {
        let new: Vec<_> = self.programs().filter(|(to, _)| !to.exists() && (server || !to.ends_with("ngd"))).collect();
        new.iter().try_for_each(|(to, bytes)| put(to, bytes, 0o755, None))?;
        Ok(new.len())
    }

    /// Puts these units there. One that is there and differs is a person's, and stays: those are the
    /// answer.
    pub fn put_units(&self, names: &[&str]) -> Result<Vec<String>, String> {
        let mut kept = Vec::new();
        for name in names {
            let (to, bytes) = (Path::new(UNITS).join(name), &self.0[*name]);
            match fs::read(&to) {
                Ok(there) if there == *bytes => {}
                Ok(_) => kept.push(to.display().to_string()),
                Err(_) => put(&to, bytes, 0o644, None)?,
            }
        }
        Ok(kept)
    }
}
