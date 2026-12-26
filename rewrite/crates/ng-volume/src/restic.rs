//! `restic`: a volume's repository at the backup target, a backup sent there, read back and restored
//! (ADR 0006).
//! What it is asked and what its answers mean. The agent runs it, in a place of its own (`confined.rs`).
//!
//! By restic 0.20.0's own code and by what it did: it tries for 15 minutes to reach a target that does
//! not answer; `check` of one backup looks for every pack that the repository's lists name, those that
//! older backups alone rest on too, and reads the folders and the data of that one backup only.

use ng_model::{Hash, Id};
use ng_nodeproto::bounded::Repository;
use ng_nodeproto::v1::{Fault, Part, Reason, Target, Tool};
use serde::Deserialize;
use std::io;
use std::path::Path;

/// What restic sees, by these names.
pub const DATA: &str = "/data";
pub const CACHE: &str = "/cache";
pub const CA: &str = "/ca.pem";
/// The one file of a backup of an empty volume, which has the tag `empty` too (ADR 0006).
pub const EMPTY: &str = "/data/nextgen-empty-volume";

/// restic's exit where there is no repository.
pub const NO_REPOSITORY: i32 = 10;
/// And where the key opens none that is there.
const WRONG_KEY: i32 = 12;
/// Of `backup`: something could not be read, and the rest was sent.
const NOT_ALL_READ: i32 = 3;

/// One run of restic.
#[derive(Clone, Copy, Debug)]
pub enum Step<'a> {
    /// The backups that the repository has. It reads their names, and writes nothing.
    List,
    /// Makes the repository.
    Init,
    /// Sends the volume.
    Backup { tags: &'a Tags<'a> },
    /// Reads back what the target has of this backup.
    Check { backup: Hash, read: Option<Part> },
    /// Writes this backup into the empty folder of a volume, and reads each file there again against
    /// what the backup says of it. What it reads is in memory still: that finds a wrong restore, and no
    /// bad disk.
    Restore { backup: Hash },
}

/// What a backup says of itself. Nothing decides by it: it is for a person who has the key.
#[derive(Debug)]
pub struct Tags<'a> {
    pub set: Id,
    /// The volume's name, after its tenant's path.
    pub volume: &'a str,
    pub empty: bool,
    /// The run's instant, in milliseconds since 1970, UTC.
    pub at_ms: i64,
}

impl Step<'_> {
    /// The arguments. No secret is in them: where the repository is and its key are in files.
    pub fn args(&self) -> Vec<String> {
        let words: &[&str] = match self {
            Step::List => &["list", "snapshots", "--no-lock"],
            Step::Init => &["init", "--quiet"],
            // One host for all: the node's own name says nothing to anyone at the target, and a volume
            // that moves would find no backup before this one to compare with.
            Step::Backup { .. } => &["backup", "--quiet", "--json", "--host", "nextgen"],
            Step::Check { .. } => &["check", "--no-lock", "--quiet"],
            // From the top, and not `ID:/data`, which would leave out the folder's own owner and mode.
            Step::Restore { .. } => &["restore", "--no-lock", "--json", "--verify", "--target", "/"],
        };
        let mut args: Vec<String> = words.iter().map(|w| (*w).to_owned()).collect();
        args.extend(["--cacert", CA].map(str::to_owned));
        match self {
            Step::List | Step::Init => {}
            Step::Backup { tags } => {
                let (tenant, name) = tags.volume.rsplit_once('/').unwrap_or(("", tags.volume));
                args.extend([format!("--time={}", utc(tags.at_ms)), format!("--tag=set={}", hex(&tags.set.0)), format!("--tag=tenant={tenant}"), format!("--tag=volume={name}")]);
                args.extend(tags.empty.then(|| "--tag=empty=1".to_owned()));
                args.push(DATA.to_owned());
            }
            Step::Check { backup, read } => {
                args.extend(read.map(|p| format!("--read-data-subset={}/{}", p.n, p.of)));
                args.push(hex(&backup.0));
            }
            Step::Restore { backup } => args.push(hex(&backup.0)),
        }
        args
    }
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// As it may stand in an address, whatever it holds.
fn coded(text: &[u8]) -> String {
    let one = |b: &u8| if b.is_ascii_alphanumeric() || b"-._~".contains(b) { char::from(*b).to_string() } else { format!("%{b:02X}") };
    text.iter().map(one).collect()
}

/// What restic said without the login's user. It puts three stars for the password itself.
pub fn unnamed(target: &Target, said: &str) -> String {
    said.replace(&format!("{}:***@", coded(target.user.as_bytes())), "").trim().replace('\n', " / ")
}

/// The end of it, which says why, as much as a report has room for.
pub fn last(said: &str) -> &str {
    &said[said.ceil_char_boundary(said.len().saturating_sub(400))..]
}

/// Where the volume's repository is, with the login. None: not at an address with a query.
pub fn address(target: &Target, repository: &Repository) -> Option<String> {
    let place = target.address.as_str().strip_prefix("https://").filter(|p| !p.contains('?'))?;
    let (user, password) = (coded(target.user.as_bytes()), coded(target.password.expose()));
    Some(format!("rest:https://{user}:{password}@{}/{repository}/", place.trim_end_matches('/')))
}

/// What a backup came to.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Sent {
    pub backup: Hash,
    pub bytes: u64,
    pub new: u64,
}

/// The last line that `backup` prints. None: it says no such thing.
pub fn sent(line: &str) -> Option<Sent> {
    #[derive(Deserialize)]
    struct Summary {
        snapshot_id: Hash,
        total_bytes_processed: u64,
        data_added: u64,
    }
    let s: Summary = serde_json::from_str(line).ok()?;
    Some(Sent { backup: s.snapshot_id, bytes: s.total_bytes_processed, new: s.data_added })
}

/// How far a restore is, by a line of it: the bytes that are there, and all. None: it says no such thing.
pub fn restored(line: &str) -> Option<(u64, u64)> {
    #[derive(Deserialize)]
    struct Status {
        total_bytes: u64,
        /// Left out as long as there are none.
        #[serde(default)]
        bytes_restored: u64,
    }
    let s: Status = serde_json::from_str(line).ok()?;
    Some((s.bytes_restored, s.total_bytes))
}

/// Takes away the file that stands for an empty volume, once that is restored: it is none of the
/// application's.
pub fn empty_again(data: &Path) -> io::Result<()> {
    let is = Path::new(EMPTY).file_name().map(|name| data.join(name));
    let all = std::fs::read_dir(data)?.take(2).map(|e| Ok(e?.path())).collect::<io::Result<Vec<_>>>()?;
    match (all.as_slice(), is) {
        ([one], Some(is)) if *one == is && std::fs::symlink_metadata(&is)?.len() == 0 => std::fs::remove_file(is),
        _ => Ok(()),
    }
}

/// Why a step failed, by its exit and by what it said last. `volume`: whose repository it is.
pub fn why(step: &Step<'_>, volume: Id, exit: Option<i32>, said: &str) -> Fault {
    // Its errors have words of the target's and of the network's. A login is masked in them.
    let refused = said.contains("unexpected HTTP response (");
    let away = ["dial tcp", "connection re", "timeout", "no such host", "x509:", "tls:", "EOF", "network is unreachable"].iter().any(|w| said.contains(w));
    let reason = match (step, exit) {
        // There is none, or the key does not open it.
        (_, Some(NO_REPOSITORY | WRONG_KEY)) => Reason::HistoryGone { volume },
        (Step::Backup { .. }, Some(NOT_ALL_READ)) => Reason::Unreadable { volume },
        _ if refused => Reason::TargetRefused,
        _ if away => Reason::TargetUnreachable,
        (Step::Check { .. } | Step::Restore { .. }, Some(1)) => Reason::CheckFailed { volume },
        _ => Reason::Tool { tool: Tool::Restic, exit: exit.unwrap_or(-1) },
    };
    crate::no(reason, last(said))
}

/// A time as restic takes it, whose zone is UTC: rounded down, so that it is never too late.
fn utc(ms: i64) -> String {
    let (days, s) = (ms.div_euclid(86_400_000), ms.rem_euclid(86_400_000) / 1000);
    // Days are counted from the first of March of a year that 400 divides, so that a leap day is the
    // last of its year.
    let z = days + 719_468;
    let (era, day) = (z.div_euclid(146_097), z.rem_euclid(146_097));
    let year = (day - day / 1460 + day / 36_524 - day / 146_096) / 365;
    let of_year = day - (365 * year + year / 4 - year / 100);
    let m = (5 * of_year + 2) / 153;
    let (d, month) = (of_year - (153 * m + 2) / 5 + 1, if m < 10 { m + 3 } else { m - 9 });
    let year = year + era * 400 + i64::from(month <= 2);
    format!("{year:04}-{month:02}-{d:02} {:02}:{:02}:{:02}", s / 3600, s / 60 % 60, s % 60)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A backup's stated time is one that a restore goes by.
    #[test]
    fn a_time_is_written_in_utc_and_rounded_down() {
        assert_eq!(utc(1_798_272_001_999), "2026-12-26 08:00:01");
        assert_eq!(utc(1_709_164_800_000), "2024-02-29 00:00:00");
        assert_eq!(utc(-1), "1969-12-31 23:59:59");
    }

    /// A password with a sign of the address's own in it must not send the login elsewhere.
    #[test]
    fn a_login_cannot_change_the_address() {
        let target = |address: &str| Target {
            address: address.parse().expect("a URL"),
            user: "a@b:c".into(),
            password: ng_nodeproto::bounded::Secret::new(b"p/%@evil.example#\xff".to_vec()).expect("a password"),
            ca: None,
        };
        let repository = format!("{}-{}", "0a".repeat(16), "0b".repeat(16));
        let name = repository.parse().expect("a name");
        let is = address(&target("https://nas.example:8000/all/"), &name).expect("an address");
        assert_eq!(is, format!("rest:https://a%40b%3Ac:p%2F%25%40evil.example%23%FF@nas.example:8000/all/{repository}/"));
        assert!(address(&target("https://nas.example/?x=1"), &name).is_none());
    }
}
