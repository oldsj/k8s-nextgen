//! Who this machine is to its cluster: one file that only root reads, made from the join file. It names
//! the machine it was made on, so that a copy of it elsewhere is no node. Once the node is removed the
//! key goes, and the rest stays: it says whose the volumes are that are still here.

use ng_crypto::{NodeKey, Pin, Pins};
use ng_model::{Hash, Id};
use ng_nodeproto::bounded::{AuthorityPin, Name, Prefix};
use ng_nodeproto::v1::{EnrollToken, Join};
use serde::{Deserialize, Serialize};
use std::fs::{self, OpenOptions};
use std::io::{ErrorKind, Write};
use std::net::Ipv6Addr;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

const FILE: &str = "identity";
/// What tells this machine from every other, unless its disk was copied with it.
const MACHINE: &str = "/etc/machine-id";

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Stored {
    server: String,
    authority: Vec<AuthorityPin>,
    node: Name,
    /// The ID of the machine that this was made on.
    machine: Id,
    incarnation: Id,
    /// PKCS #8, in hex. None: the node was removed.
    key: Option<String>,
    /// The join file's token, until the control plane has taken this key for it.
    token: Option<EnrollToken>,
    /// Where the node is in the cluster's network, as the last `Welcome` had it: an agent that
    /// starts with no control plane there still knows it.
    network: Option<Network>,
}

#[derive(Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Network {
    pub address: Ipv6Addr,
    pub prefix: Prefix,
}

pub struct Identity {
    path: PathBuf,
    stored: Stored,
    pub key: NodeKey,
    pub pins: Pins,
}

/// An identity in the UUIDv7 layout: 48 bits of the time in milliseconds, then random bits.
pub fn fresh() -> Result<Id, String> {
    let mut b: [u8; 16] = ng_crypto::random().map_err(|e| e.to_string())?;
    let ms = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis());
    b[..6].copy_from_slice(&ms.to_be_bytes()[10..]);
    b[6] = 0x70 | (b[6] & 0x0f);
    b[8] = 0x80 | (b[8] & 0x3f);
    Ok(Id(b))
}

fn named(path: &Path, e: &dyn std::fmt::Display) -> String {
    format!("{}: {e}", path.display())
}

fn unhex(text: &str) -> Option<Vec<u8>> {
    let two = |d: &[u8; 2]| u8::from_str_radix(std::str::from_utf8(d).ok()?, 16).ok();
    let (pairs, rest) = text.as_bytes().as_chunks::<2>();
    if rest.is_empty() { pairs.iter().map(two).collect() } else { None }
}

/// This machine's ID, by which its system knows it.
fn machine() -> Result<Id, String> {
    let path = Path::new(MACHINE);
    let text = fs::read_to_string(path).map_err(|e| named(path, &e))?;
    serde_json::from_value(text.trim().into()).map_err(|e| named(path, &e))
}

fn stored(path: &Path) -> Result<Option<Stored>, String> {
    match fs::read(path) {
        Ok(text) => serde_json::from_slice(&text).map(Some).map_err(|e| named(path, &e)),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
        Err(e) => Err(named(path, &e)),
    }
}

/// The network of the node that this machine is, or was until it was removed.
pub fn network(state: &Path) -> Result<Option<Network>, String> {
    let path = state.join(FILE);
    let stored = stored(&path)?.ok_or_else(|| named(&path, &"it is not there"))?;
    Ok(stored.network)
}

/// A join file. None: it is not there.
fn joining(file: &Path) -> Result<Option<Join>, String> {
    match fs::read(file) {
        Ok(text) => serde_json::from_slice(text.trim_ascii()).map(Some).map_err(|e| named(file, &e)),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
        Err(e) => Err(named(file, &e)),
    }
}

impl Stored {
    /// That of a machine which has a join file and no node yet.
    fn new(join: Join, machine: Id) -> Result<Stored, String> {
        let key = NodeKey::generate().and_then(|k| k.to_pkcs8()).map_err(|e| e.to_string())?;
        let key = key.iter().map(|b| format!("{b:02x}")).collect();
        Ok(Stored { server: join.server, authority: join.authority, node: join.node, machine, incarnation: fresh()?, key: Some(key), token: Some(join.token), network: None })
    }
}

impl Identity {
    /// This machine's, or a new one from the join file when it has none. None: its node was removed,
    /// and there is no join file for another.
    ///
    /// Until the control plane has taken its key, an identity is no more than the join file that it was
    /// made from: another file, given after the first came too late, takes its place. The same file does
    /// not, since the control plane may have taken the key without this machine having heard so. One that
    /// was taken is never replaced.
    pub fn open(state: &Path, join: Option<&Path>) -> Result<Option<Identity>, String> {
        let (path, here) = (state.join(FILE), machine()?);
        let before = stored(&path)?;
        if let Some(s) = before.as_ref().filter(|s| s.machine != here) {
            let why = format!("it was made on another machine, or this one has a new {MACHINE} since, and only that machine is node {0}. For this one to be it: `nextgen node remove {0}` on the cluster, move {1} away, `nextgen node add {0}`, and `nextgen join` with that file here. The volumes of before stay on their disk, and are not taken back", s.node, state.display());
            return Err(named(&path, &why));
        }
        let (removed, before) = (before.is_some(), before.filter(|s| s.key.is_some()));
        let join = || join.map_or(Ok(None), joining);
        let stored = match before {
            Some(taken) if taken.token.is_none() => taken,
            Some(waits) => match join()? {
                Some(j) if waits.token.as_ref().is_none_or(|t| t.expose() != j.token.expose()) => Stored::new(j, here)?,
                Some(_) | None => waits,
            },
            None => match join()? {
                Some(j) => Stored::new(j, here)?,
                None if removed => return Ok(None),
                None => return Err(named(&path, &"it is not there, and no join file was given")),
            },
        };
        let key = stored.key.as_deref().and_then(unhex).ok_or_else(|| named(&path, &"its key is not hex"))?;
        let key = NodeKey::from_pkcs8(&key).map_err(|e| named(&path, &e))?;
        let pins = stored.authority.iter().map(|p| p.as_str().parse::<Pin>()).collect::<Result<Vec<_>, _>>().map_err(|e| named(&path, &e))?;
        let pins = Pins::new(pins).ok_or_else(|| named(&path, &"it names no authority to trust"))?;
        let identity = Identity { path, stored, key, pins };
        // On the disk before the key is shown to anyone: a control plane binds the first it sees.
        identity.write()?;
        Ok(Some(identity))
    }

    fn write(&self) -> Result<(), String> {
        let new = self.path.with_extension("new");
        let bytes = serde_json::to_vec(&self.stored).map_err(|e| e.to_string())?;
        let write = || {
            let _ = fs::remove_file(&new);
            let mut f = OpenOptions::new().write(true).create_new(true).mode(0o600).open(&new)?;
            f.write_all(&bytes)?;
            f.sync_all()?;
            fs::rename(&new, &self.path)?;
            self.path.parent().map_or(Ok(()), |folder| fs::File::open(folder)?.sync_all())
        };
        write().map_err(|e: std::io::Error| named(&self.path, &e))
    }

    /// The control plane took this key: the token has done its work.
    pub fn welcomed(&mut self, network: Network) -> Result<(), String> {
        if self.stored.token.is_none() && self.stored.network == Some(network) {
            return Ok(());
        }
        self.stored.token = None;
        self.stored.network = Some(network);
        self.write()
    }

    /// The control plane has removed the node: its key is good for nothing, and goes.
    pub fn removed(mut self) -> Result<(), String> {
        (self.stored.key, self.stored.token) = (None, None);
        self.write()
    }

    pub fn server(&self) -> &str {
        &self.stored.server
    }

    pub fn node(&self) -> &Name {
        &self.stored.node
    }

    pub fn incarnation(&self) -> Id {
        self.stored.incarnation
    }

    pub fn token(&self) -> Option<&EnrollToken> {
        self.stored.token.as_ref()
    }

    pub fn network(&self) -> Option<Network> {
        self.stored.network
    }
}

/// The SHA-256 of bytes, as the protocol has it.
pub fn sha256(bytes: &[u8]) -> Hash {
    Hash(ng_crypto::sha256(bytes))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A key that the control plane took and that is lost locks the machine out, and one that it never
    /// took must not keep the next join file out.
    #[test]
    fn a_join_file_replaces_what_no_control_plane_has_taken() {
        let state = std::env::temp_dir().join(format!("ng-agent-identity-{}", std::process::id()));
        fs::create_dir_all(&state).expect("a folder");
        let file = state.join("join");
        let given = |token: u8| {
            let token = EnrollToken::new(vec![token; 32]).expect("a token");
            let join = Join { server: "192.0.2.1:7643".into(), authority: vec![format!("sha384:{}", "0".repeat(96)).parse().expect("a pin")], node: "two".parse().expect("a name"), token };
            fs::write(&file, serde_json::to_vec(&join).expect("JSON")).expect("a file");
        };
        let key = || {
            let identity = Identity::open(&state, Some(&file)).expect("an identity").expect("one that was not removed");
            (identity.key.public(), identity)
        };
        given(1);
        let first = key().0;
        assert_eq!(key().0, first, "the same file, read again");
        given(2);
        let (second, mut identity) = key();
        assert_ne!(second, first, "another file");
        identity.welcomed(Network { address: Ipv6Addr::LOCALHOST, prefix: Prefix::new(Ipv6Addr::new(0xfd00, 1, 2, 0, 0, 0, 0, 0), 48).expect("a prefix") }).expect("written");
        given(3);
        assert_eq!(key().0, second, "one that was taken");
        fs::remove_dir_all(&state).expect("removed");
    }
}
