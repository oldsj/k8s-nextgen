//! The credential file: one line per token, holding the token's SHA-256 and never the token.
//!
//! ```text
//! v2 <sha256 hex> <actor id> <person> <role> <tenant path> <expires unix seconds | never>
//! ```
//!
//! `ngd token add` appends a line and prints the token; `ngd token remove` drops its line. A
//! line for a person who already has one, expired or not, takes that line's actor: the same
//! person is the same writer while any of their lines is in the file. A person whose last line
//! went is a new actor when added again. The server reads the file again whenever it changes,
//! so a token added or removed while it runs takes effect at its next request; enrolment
//! (`ng-admission`) makes the actors and grants the lines describe.

use crate::proof::Actor;
use crate::{Role, id_text, parse_id};
use ng_model::Id;
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

/// One line of the file.
#[derive(Clone, Debug, PartialEq, Eq)]
struct Credential {
    hash: String,
    actor: Id,
    person: String,
    role: Role,
    tenant: String,
    expires: Option<i64>,
}

/// A line as enrolment reads it: whose it is, the role and tenant it holds, and whether it
/// has expired. It carries no token and no hash.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Line {
    pub actor: Id,
    pub person: String,
    pub role: Role,
    pub tenant: String,
    pub expired: bool,
}

fn hash(token: &str) -> String {
    Sha256::digest(token.as_bytes()).iter().map(|b| format!("{b:02x}")).collect()
}

fn now_secs() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

fn parse_line(line: &str) -> Result<Credential, String> {
    let f: Vec<&str> = line.split_whitespace().collect();
    let [v, hash, actor, person, role, tenant, expires] = f.as_slice() else {
        return Err(format!("a line has {} words, not 7", f.len()));
    };
    if *v != "v2" {
        return Err(format!("a line of version {v:?}"));
    }
    let actor = parse_id(actor).ok_or_else(|| format!("actor {actor:?}"))?;
    let role = Role::parse(role).ok_or_else(|| format!("role {role:?}"))?;
    let expires = match *expires {
        "never" => None,
        s => Some(s.parse::<i64>().map_err(|_| format!("expires {s:?}"))?),
    };
    Ok(Credential { hash: (*hash).to_owned(), actor, person: (*person).to_owned(), role, tenant: (*tenant).to_owned(), expires })
}

/// Reads every credential in the file.
fn read_file(path: &Path) -> Result<Vec<Credential>, String> {
    let text = std::fs::read_to_string(path).map_err(|e| format!("{}: {e}", path.display()))?;
    text.lines().filter(|l| !l.trim().is_empty()).map(parse_line).collect()
}

fn random_bytes<const N: usize>() -> Result<[u8; N], String> {
    let mut b = [0u8; N];
    std::fs::File::open("/dev/urandom").and_then(|mut f| f.read_exact(&mut b)).map_err(|e| format!("random bytes: {e}"))?;
    Ok(b)
}

fn random_token() -> Result<String, String> {
    Ok(random_bytes::<32>()?.iter().map(|x| format!("{x:02x}")).collect())
}

/// A new actor's identity: random, laid out as a version 4 UUID.
fn random_actor() -> Result<Id, String> {
    let mut b = random_bytes::<16>()?;
    b[6] = 0x40 | (b[6] & 0x0f);
    b[8] = 0x80 | (b[8] & 0x3f);
    Ok(Id(b))
}

/// "1h", "30m", "45s", "2d" or "never", as the unix second it ends at.
fn expiry(s: &str) -> Result<Option<i64>, String> {
    if s == "never" {
        return Ok(None);
    }
    let (n, unit) = s.split_at(s.len().saturating_sub(1));
    let n: i64 = n.parse().map_err(|_| format!("expires {s:?}: Ns, Nm, Nh, Nd or never"))?;
    let secs = match unit {
        "s" => n,
        "m" => n * 60,
        "h" => n * 3600,
        "d" => n * 86400,
        _ => return Err(format!("expires {s:?}: Ns, Nm, Nh, Nd or never")),
    };
    Ok(Some(now_secs() + secs))
}

/// Makes a token for a person and appends its line to the file. Returns the token.
pub fn add_token(path: &Path, person: &str, role: &str, tenant: &str, expires: &str) -> Result<String, String> {
    if !ng_kinds::valid_name(person) {
        return Err(format!("person {person:?} is not a valid name"));
    }
    let role = Role::parse(role).ok_or_else(|| format!("role {role:?}: admin or reader"))?;
    if tenant != "root" && !tenant.starts_with("root/") {
        return Err(format!("tenant {tenant:?}: a path from root"));
    }
    let expires = expiry(expires)?;
    let existing = if path.exists() { read_file(path)? } else { Vec::new() };
    let actor = match existing.iter().find(|c| c.person == person) {
        Some(c) => c.actor,
        None => random_actor()?,
    };
    let token = random_token()?;
    let line = format!(
        "v2 {} {} {person} {} {tenant} {}\n",
        hash(&token),
        id_text(actor),
        role.name(),
        expires.map_or("never".to_owned(), |e| e.to_string())
    );
    let mut opts = std::fs::OpenOptions::new();
    opts.create(true).append(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut opts, 0o600);
    let mut f = opts.open(path).map_err(|e| format!("{}: {e}", path.display()))?;
    f.write_all(line.as_bytes()).map_err(|e| format!("{}: {e}", path.display()))?;
    Ok(token)
}

/// Drops a token's line from the file.
pub fn remove_token(path: &Path, token: &str) -> Result<(), String> {
    let h = hash(token.trim());
    let text = std::fs::read_to_string(path).map_err(|e| format!("{}: {e}", path.display()))?;
    let kept: Vec<&str> = text.lines().filter(|l| l.split_whitespace().nth(1) != Some(h.as_str())).collect();
    if kept.len() == text.lines().count() {
        return Err("no such token in the file".into());
    }
    let mut out = kept.join("\n");
    if !out.is_empty() {
        out.push('\n');
    }
    let tmp = path.with_extension("tmp");
    std::fs::write(&tmp, out).and_then(|()| std::fs::rename(&tmp, path)).map_err(|e| format!("{}: {e}", path.display()))
}

struct Loaded {
    stamp: Option<(SystemTime, u64)>,
    by_hash: HashMap<String, Credential>,
    generation: u64,
}

/// The server's view of the credential file, read again when it changes.
pub struct Auth {
    path: PathBuf,
    state: Mutex<Loaded>,
}

impl Auth {
    pub fn open(path: &Path) -> Result<Auth, String> {
        let a = Auth { path: path.to_owned(), state: Mutex::new(Loaded { stamp: None, by_hash: HashMap::new(), generation: 0 }) };
        a.reload(true)?;
        Ok(a)
    }

    fn reload(&self, first: bool) -> Result<(), String> {
        let meta = std::fs::metadata(&self.path).map_err(|e| format!("{}: {e}", self.path.display()))?;
        let stamp = Some((meta.modified().unwrap_or(UNIX_EPOCH), meta.len()));
        let mut st = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if !first && st.stamp == stamp {
            return Ok(());
        }
        let creds = read_file(&self.path)?;
        st.by_hash = creds.into_iter().map(|c| (c.hash.clone(), c)).collect();
        st.stamp = stamp;
        st.generation += 1;
        Ok(())
    }

    /// The file's lines, and a number that moves each time the file is read again. A file that
    /// cannot be read keeps the last lines read.
    pub fn lines(&self) -> (u64, Vec<Line>) {
        let _ = self.reload(false);
        let st = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let now = now_secs();
        let mut out: Vec<Line> = st
            .by_hash
            .values()
            .map(|c| Line {
                actor: c.actor,
                person: c.person.clone(),
                role: c.role,
                tenant: c.tenant.clone(),
                expired: c.expires.is_some_and(|e| e <= now),
            })
            .collect();
        out.sort_by(|a, b| (&a.person, &a.tenant, a.role.name()).cmp(&(&b.person, &b.tenant, b.role.name())));
        (st.generation, out)
    }

    /// The actor a bearer token is, or None for a token that is unknown or has expired. A file
    /// that cannot be read keeps the last credentials read.
    pub fn check(&self, token: &str) -> Option<Actor> {
        let _ = self.reload(false);
        let st = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let h = hash(token);
        let c = st.by_hash.get(&h)?;
        if c.expires.is_some_and(|e| e <= now_secs()) {
            return None;
        }
        Some(Actor::new(c.actor, c.person.clone(), c.role, c.tenant.clone(), h))
    }

    /// Whether an actor's token is still in the file and unexpired: checked again inside a
    /// write's turn, so a token removed while its request waited writes nothing.
    pub fn still(&self, a: &Actor) -> bool {
        let _ = self.reload(false);
        let st = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        st.by_hash.get(a.hash()).is_some_and(|c| c.actor == a.id() && !c.expires.is_some_and(|e| e <= now_secs()))
    }
}
