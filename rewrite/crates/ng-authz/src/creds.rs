//! The credential file: one line per token, holding the token's SHA-256 and never the token.
//!
//! ```text
//! v1 <sha256 hex> <person> <role> <tenant path> <expires unix seconds | never>
//! ```
//!
//! `ngd token add` appends a line and prints the token; `ngd token remove` drops its line. The
//! server reads the file again whenever it changes, so a token added or removed while it runs
//! takes effect at the next request. Every person, the root token's and a second one alike,
//! is made the same way.

use crate::{Caller, Role};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

/// One line of the file.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Credential {
    pub hash: String,
    pub person: String,
    pub role: Role,
    pub tenant: String,
    pub expires: Option<i64>,
}

fn hash(token: &str) -> String {
    Sha256::digest(token.as_bytes()).iter().map(|b| format!("{b:02x}")).collect()
}

fn now_secs() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

fn parse_line(line: &str) -> Result<Credential, String> {
    let f: Vec<&str> = line.split_whitespace().collect();
    let [v, hash, person, role, tenant, expires] = f.as_slice() else {
        return Err(format!("a line has {} words, not 6", f.len()));
    };
    if *v != "v1" {
        return Err(format!("a line of version {v:?}"));
    }
    let role = Role::parse(role).ok_or_else(|| format!("role {role:?}"))?;
    let expires = match *expires {
        "never" => None,
        s => Some(s.parse::<i64>().map_err(|_| format!("expires {s:?}"))?),
    };
    Ok(Credential { hash: (*hash).to_owned(), person: (*person).to_owned(), role, tenant: (*tenant).to_owned(), expires })
}

/// Reads every credential in the file.
pub fn read_file(path: &Path) -> Result<Vec<Credential>, String> {
    let text = std::fs::read_to_string(path).map_err(|e| format!("{}: {e}", path.display()))?;
    text.lines().filter(|l| !l.trim().is_empty()).map(parse_line).collect()
}

fn random_token() -> Result<String, String> {
    let mut b = [0u8; 32];
    std::fs::File::open("/dev/urandom").and_then(|mut f| f.read_exact(&mut b)).map_err(|e| format!("random bytes: {e}"))?;
    Ok(b.iter().map(|x| format!("{x:02x}")).collect())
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
    let token = random_token()?;
    let line = format!(
        "v1 {} {person} {} {tenant} {}\n",
        hash(&token),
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
}

/// The server's view of the credential file, read again when it changes.
pub struct Auth {
    path: PathBuf,
    state: Mutex<Loaded>,
}

impl Auth {
    pub fn open(path: &Path) -> Result<Auth, String> {
        let a = Auth { path: path.to_owned(), state: Mutex::new(Loaded { stamp: None, by_hash: HashMap::new() }) };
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
        Ok(())
    }

    /// Every person the file names.
    pub fn persons(&self) -> Vec<String> {
        let st = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut p: Vec<String> = st.by_hash.values().map(|c| c.person.clone()).collect();
        p.sort();
        p.dedup();
        p
    }

    /// The caller a bearer token is, or None for a token that is unknown or has expired. A file
    /// that cannot be read keeps the last credentials read.
    pub fn check(&self, token: &str) -> Option<Caller> {
        let _ = self.reload(false);
        let st = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let c = st.by_hash.get(&hash(token))?;
        if c.expires.is_some_and(|e| e <= now_secs()) {
            return None;
        }
        Some(Caller { person: c.person.clone(), role: c.role, tenant: c.tenant.clone() })
    }
}
