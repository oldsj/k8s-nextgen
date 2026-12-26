//! The credential file: one line per token, holding the token's SHA-256 and never the token.
//!
//! ```text
//! v2 <sha256 hex> <actor id> <person> <role> <tenant path> <expires unix seconds | never> [<agent> <agent actor id>]
//! ```
//!
//! `ngd token add` adds a line and prints the token; `ngd token remove` drops its line; `ngd token
//! list` says whose each line is, and names it by the start of its token's hash. A line for a person who already has one of their own, expired or not, takes that line's actor: the
//! same person is the same writer while any of their own lines is in the file. A person whose
//! last own line went is a new actor when added again, though an agent's line still names them.
//!
//! A line with an agent is a token of that agent acting for the person (ADR 0004). The person
//! is the writer of what it writes; the agent is an actor of its own, the one the line's role
//! is granted to. In a tenant it holds the lower of what its own line gives and what the
//! person's own lines give there now (ADR 0022), so a line for an agent is made only for a
//! person who has one, and gives nothing once they have none. A line for an agent that already
//! has one for the same person takes that line's agent actor.
//!
//! The server reads the file again whenever it changes, so a token added or removed while it
//! runs takes effect at its next request, and it looks once a second with nobody asking; enrollment
//! (`ng-admission`) makes the actors and grants the lines describe.
//!
//! A file that is missing or does not parse admits no token until it reads again, and the
//! server prints why when it finds it so: when the file goes, and at each changed file that
//! still does not parse. The last lines read are kept for enrollment meanwhile, so a slip in the
//! file retires no actor and no grant.
//!
//! Each line has a key, derived from its token's SHA-256 and not the hash itself. Enrollment
//! binds a line's key to the tenant its path named when the line was first enrolled, and a token
//! reaches only the tenant its line is bound to: a line whose tenant was deleted is dead, even
//! when a new tenant is made at the same path.

use crate::proof::{Actor, Held};
use crate::{Role, id_text, parse_id};
use ng_model::Id;
use serde_json::{Value as Json, json};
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
    agent: Option<Agent>,
}

/// An agent acting for a line's person: its name and its own actor identity.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Agent {
    pub name: String,
    pub actor: Id,
}

impl Credential {
    /// The actor the line's role is granted to: its agent, if it has one, else its person.
    fn grantee(&self) -> Id {
        self.agent.as_ref().map_or(self.actor, |a| a.actor)
    }

    fn in_force(&self) -> bool {
        self.in_force_at(now_secs())
    }

    fn in_force_at(&self, now: i64) -> bool {
        self.expires.is_none_or(|e| e > now)
    }

    fn held(&self) -> Held {
        Held { key: line_key(&self.hash), role: self.role, path: self.tenant.clone() }
    }
}

/// A line as enrollment reads it: whose it is, the role and tenant it holds, whether it has
/// expired, and its key. It carries no token and no hash.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Line {
    pub key: Id,
    pub actor: Id,
    pub person: String,
    pub role: Role,
    pub tenant: String,
    pub expired: bool,
    /// The agent the line is a token of, acting for the person; the line's role is the agent's.
    pub agent: Option<Agent>,
}

/// What an enrollment rests on: the file as it was last read, and the first end of a line in force.
/// It is another once the file was read again or a line has run out.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Standing {
    generation: u64,
    ends: Option<i64>,
}

fn hash(token: &str) -> String {
    Sha256::digest(token.as_bytes()).iter().map(|b| format!("{b:02x}")).collect()
}

/// A line's key: the first 16 bytes of the SHA-256 of a fixed prefix and the line's hash, so
/// the store can hold it without holding the hash the file holds.
pub(crate) fn line_key(hash: &str) -> Id {
    let d = Sha256::digest(format!("ng line key\n{hash}").as_bytes());
    let mut b = [0u8; 16];
    b.copy_from_slice(&d[..16]);
    Id(b)
}

fn now_secs() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

fn parse_line(line: &str) -> Result<Credential, String> {
    let f: Vec<&str> = line.split_whitespace().collect();
    let (v, hash, actor, person, role, tenant, expires, agent) = match f.as_slice() {
        [v, hash, actor, person, role, tenant, expires] => (v, hash, actor, person, role, tenant, expires, None),
        [v, hash, actor, person, role, tenant, expires, name, id] => {
            let id = parse_id(id).ok_or_else(|| format!("agent actor {id:?}"))?;
            (v, hash, actor, person, role, tenant, expires, Some(Agent { name: (*name).to_owned(), actor: id }))
        }
        _ => return Err(format!("a line has {} words, not 7 or 9", f.len())),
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
    Ok(Credential { hash: (*hash).to_owned(), actor, person: (*person).to_owned(), role, tenant: (*tenant).to_owned(), expires, agent })
}

fn read_text(path: &Path) -> Result<String, String> {
    std::fs::read_to_string(path).map_err(|e| format!("{}: {e}", path.display()))
}

/// Every credential in the file's text.
fn parse(text: &str) -> Result<Vec<Credential>, String> {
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

/// How long a token lasts when nobody says.
pub const USUAL_END: &str = "90d";
/// How much of a hash tells one line from the others, in hex digits.
const PART: usize = 12;
/// The least that `ngd token remove` takes of one.
const LEAST: usize = 8;

/// Makes a token for a person, or for an agent acting for them, and adds its line to the file.
/// Returns the token.
pub fn add_token(path: &Path, person: &str, role: &str, tenant: &str, expires: &str, agent: Option<&str>) -> Result<String, String> {
    if !ng_kinds::valid_name(person) {
        return Err(format!("person {person:?} is not a valid name"));
    }
    if let Some(a) = agent
        && !ng_kinds::valid_name(a)
    {
        return Err(format!("agent {a:?} is not a valid name"));
    }
    let role = Role::parse(role).ok_or_else(|| format!("role {role:?}: admin or reader"))?;
    // A line that does not parse again would shut everyone out.
    let mut parts = tenant.split('/');
    if parts.next() != Some("root") || !parts.all(ng_kinds::valid_name) {
        return Err(format!("tenant {tenant:?}: a path from root, such as root/home"));
    }
    let expires = expiry(expires)?;
    let _alone = alone(path)?;
    let mut text = if path.exists() { read_text(path)? } else { String::new() };
    let existing = parse(&text)?;
    let own = existing.iter().find(|c| c.person == person && c.agent.is_none()).map(|c| c.actor);
    let actor = match (own, agent) {
        (Some(id), _) => id,
        (None, None) => random_actor()?,
        (None, Some(a)) => {
            return Err(format!("{person} has no token of their own in the file, and agent {a} would hold nothing: an agent holds no more than its person does. Add theirs first"));
        }
    };
    let agent = match agent {
        None => String::new(),
        Some(name) => {
            let same = existing.iter().find_map(|c| c.agent.as_ref().filter(|a| c.actor == actor && a.name == name));
            let id = match same {
                Some(a) => a.actor,
                None => random_actor()?,
            };
            format!(" {name} {}", id_text(id))
        }
    };
    let token = random_token()?;
    let line = format!(
        "v2 {} {} {person} {} {tenant} {}{agent}\n",
        hash(&token),
        id_text(actor),
        role.name(),
        expires.map_or("never".to_owned(), |e| e.to_string())
    );
    if !text.is_empty() && !text.ends_with('\n') {
        text.push('\n');
    }
    replace(path, &(text + &line))?;
    Ok(token)
}

/// Drops a token's line from the file.
pub fn remove_token(path: &Path, token: &str) -> Result<(), String> {
    remove(path, &hash(token.trim()))
}

/// Drops the one line whose token's hash begins with `part`: for whoever does not have the token.
pub fn remove_hash(path: &Path, part: &str) -> Result<(), String> {
    if part.len() < LEAST || !part.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')) {
        return Err(format!("a hash is given by its first {LEAST} hex digits or more, as the list has them"));
    }
    remove(path, part)
}

/// Drops the line whose hash begins with `start`, and nothing when more than one does.
fn remove(path: &Path, start: &str) -> Result<(), String> {
    let _alone = alone(path)?;
    let text = read_text(path)?;
    let it = |l: &&str| l.split_whitespace().nth(1).is_some_and(|h| h.starts_with(start));
    match text.lines().filter(it).count() {
        0 => return Err("no such token in the file".into()),
        1 => {}
        n => return Err(format!("{n} tokens have a hash that begins so: give more of it")),
    }
    let kept: String = text.lines().filter(|l| !it(l)).map(|l| format!("{l}\n")).collect();
    replace(path, &kept)
}

/// Every line of the file, for whoever may read the file: whose it is, its role and tenant, when it
/// ends in milliseconds since 1970 (`null`: never), and the start of its token's hash.
pub fn list_tokens(path: &Path) -> Result<Json, String> {
    let one = |c: Credential| {
        json!({
            "hash": c.hash.get(..PART).unwrap_or(&c.hash),
            "person": c.person,
            "agent": c.agent.map(|a| a.name),
            "role": c.role.name(),
            "tenant": c.tenant,
            "ends": c.expires.map(|e| e.saturating_mul(1000)),
        })
    };
    Ok(parse(&read_text(path)?)?.into_iter().map(one).collect())
}

fn folder(path: &Path) -> &Path {
    path.parent().filter(|p| !p.as_os_str().is_empty()).unwrap_or(Path::new("."))
}

/// Holds the file's folder until dropped, so two commands that change the file take turns and
/// neither loses the other's line.
fn alone(path: &Path) -> Result<std::fs::File, String> {
    let dir = folder(path);
    std::fs::File::open(dir).and_then(|f| f.lock().map(|()| f)).map_err(|e| format!("{}: {e}", dir.display()))
}

/// Puts a new text in the file's place, whole or not at all. The new file is its owner's alone
/// from the moment it is made, has no permission the old one had not, and stays with the old
/// one's owner, so the server still reads it when root ran the command.
fn replace(path: &Path, text: &str) -> Result<(), String> {
    use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt, fchown};
    let tmp = path.with_extension("tmp");
    let write = || -> std::io::Result<()> {
        // One left by a command that was cut off: this one holds the folder.
        match std::fs::remove_file(&tmp) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e),
            Ok(()) | Err(_) => {}
        }
        let mut f = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&tmp)?;
        f.write_all(text.as_bytes())?;
        if let Ok(old) = std::fs::metadata(path) {
            let new = f.metadata()?;
            if (old.uid(), old.gid()) != (new.uid(), new.gid()) {
                fchown(&f, Some(old.uid()), Some(old.gid()))?;
            }
            f.set_permissions(std::fs::Permissions::from_mode(old.mode() & 0o600))?;
        }
        f.sync_all()?;
        std::fs::rename(&tmp, path)?;
        std::fs::File::open(folder(path))?.sync_all()
    };
    write().map_err(|e| format!("{}: {e}", path.display()))
}

/// A file's modification time, length, inode and change time. The first two can be the same of two
/// files: a copy keeps the time it was given.
type Stamp = (SystemTime, u64, u64, (i64, i64));

fn stamp(m: &std::fs::Metadata) -> Stamp {
    use std::os::unix::fs::MetadataExt;
    (m.modified().unwrap_or(UNIX_EPOCH), m.len(), m.ino(), (m.ctime(), m.ctime_nsec()))
}

struct Loaded {
    /// The file's stamp at the last read, whether it parsed or not.
    seen: Option<Stamp>,
    by_hash: HashMap<String, Credential>,
    generation: u64,
    /// Why the file does not read, while it does not. No token is admitted meanwhile.
    trouble: Option<String>,
}

/// The server's view of the credential file, read again when it changes.
pub struct Auth {
    path: PathBuf,
    state: Mutex<Loaded>,
}

impl Auth {
    /// Opens the file. One that is missing or does not parse is refused here, so a server
    /// does not start on it.
    pub fn open(path: &Path) -> Result<Auth, String> {
        let a = Auth { path: path.to_owned(), state: Mutex::new(Loaded { seen: None, by_hash: HashMap::new(), generation: 0, trouble: None }) };
        a.reload()?;
        Ok(a)
    }

    /// Reads the file again when its stamp moved. Err while the file is missing or does not
    /// parse; the reason is printed when it is new, and at each changed file that still fails.
    fn reload(&self) -> Result<(), String> {
        let mut st = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let stamp = match std::fs::metadata(&self.path) {
            Ok(m) => stamp(&m),
            Err(e) => {
                // Read it again once it is back, whatever its stamp.
                st.seen = None;
                let why = format!("{}: {e}", self.path.display());
                if st.trouble.as_deref() != Some(why.as_str()) {
                    eprintln!("tokens: the credential file does not read: {why}. No token is admitted until it reads again");
                    st.trouble = Some(why.clone());
                }
                return Err(why);
            }
        };
        if st.seen == Some(stamp) {
            return st.trouble.clone().map_or(Ok(()), Err);
        }
        st.seen = Some(stamp);
        match read_text(&self.path).and_then(|t| parse(&t)) {
            Ok(creds) => {
                if let Some(old) = st.trouble.take() {
                    eprintln!("tokens: the credential file {} reads again (it did not: {old}); its tokens are admitted", self.path.display());
                }
                st.by_hash = creds.into_iter().map(|c| (c.hash.clone(), c)).collect();
                st.generation += 1;
                Ok(())
            }
            Err(why) => {
                eprintln!("tokens: the credential file {} does not parse: {why}. No token is admitted until it reads again", self.path.display());
                st.trouble = Some(why.clone());
                Err(why)
            }
        }
    }

    /// How the file stands now, with one look at its stamp and no copy of a line.
    pub fn standing(&self) -> Standing {
        let _ = self.reload();
        standing(&self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner), now_secs())
    }

    /// The file's lines, and how it stood when they were read. While the file does not read, the
    /// last lines read stay, so enrollment changes nothing but for a line that runs out; no token
    /// is admitted meanwhile.
    pub fn lines(&self) -> (Standing, Vec<Line>) {
        let _ = self.reload();
        let st = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let now = now_secs();
        let mut out: Vec<Line> = st
            .by_hash
            .values()
            .map(|c| Line {
                key: line_key(&c.hash),
                actor: c.actor,
                person: c.person.clone(),
                role: c.role,
                tenant: c.tenant.clone(),
                expired: !c.in_force_at(now),
                agent: c.agent.clone(),
            })
            .collect();
        out.sort_by(|a, b| (&a.person, &a.tenant, a.role.name(), a.key).cmp(&(&b.person, &b.tenant, b.role.name(), b.key)));
        (standing(&st, now), out)
    }

    /// The actor a bearer token is, or None for a token that is unknown or has expired, and
    /// for every token while the file does not read.
    pub fn check(&self, token: &str) -> Option<Actor> {
        self.actor(&hash(token))
    }

    /// The same token's actor as the file has it now, or None once its line is gone, has expired
    /// or names another: asked again inside a write's turn, so a token removed while its request
    /// waited writes nothing, nor does an agent whose person lost the role meanwhile.
    pub fn again(&self, a: &Actor) -> Option<Actor> {
        self.actor(a.hash()).filter(|now| now.id() == a.id() && now.writer() == a.writer())
    }

    fn actor(&self, hash: &str) -> Option<Actor> {
        self.reload().ok()?;
        let st = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let c = st.by_hash.get(hash).filter(|c| c.in_force())?;
        let person = c.agent.as_ref().map(|_| in_force(&st, c.actor));
        Some(Actor::new(c.grantee(), c.person.clone(), c.held(), hash.to_owned(), c.actor, c.agent.as_ref().map(|a| a.name.clone()), person))
    }

    /// When the last of a person's own lines in force runs out, in milliseconds since 1970. None: one
    /// of them never does. With none in force it is 0, so what rests on it is over.
    pub fn last_end(&self, person: Id) -> Option<i64> {
        let _ = self.reload();
        let st = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let own = st.by_hash.values().filter(|c| c.actor == person && c.agent.is_none() && c.in_force());
        own.map(|c| c.expires).try_fold(0, |last, end| Some(last.max(end? * 1000)))
    }

    /// The lines in force that give a role to this person or this agent, now: none
    /// while the file does not read.
    pub(crate) fn held(&self, actor: Id) -> Vec<Held> {
        if self.reload().is_err() {
            return Vec::new();
        }
        in_force(&self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner), actor)
    }
}

fn standing(st: &Loaded, now: i64) -> Standing {
    Standing { generation: st.generation, ends: st.by_hash.values().filter_map(|c| c.expires).filter(|e| *e > now).min() }
}

fn in_force(st: &Loaded, actor: Id) -> Vec<Held> {
    st.by_hash.values().filter(|c| c.grantee() == actor && c.in_force()).map(Credential::held).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_line_is_listed_and_removed_by_its_hash_and_no_token_is_shown() {
        let dir = std::env::temp_dir().join(format!("ng-authz-tokens-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("a folder");
        let file = dir.join("tokens");
        let ann = add_token(&file, "ann", "admin", "root", USUAL_END, None).expect("a token");
        let bob = add_token(&file, "bob", "reader", "root/home", "never", None).expect("a token");
        for tenant in ["", "home", "root/", "root//a", "root/a b", "root/a\nb", "root/a/"] {
            assert!(add_token(&file, "cat", "reader", tenant, "never", None).is_err(), "{tenant:?}");
        }
        let all = list_tokens(&file).expect("a list");
        assert_eq!((&all[1]["person"], &all[1]["role"], &all[1]["tenant"], &all[1]["ends"]), (&json!("bob"), &json!("reader"), &json!("root/home"), &Json::Null));
        let days = (all[0]["ends"].as_i64().expect("an end") / 1000 - now_secs() + 60) / 86_400;
        assert_eq!(days, 90);
        assert!(!all.to_string().contains(&ann) && !all.to_string().contains(&hash(&ann)));

        // A start that is not one line's takes none.
        assert!(remove_hash(&file, "").is_err() && remove_hash(&file, &hash(&bob)[..LEAST - 1]).is_err());
        assert!(remove_hash(&file, &bob).is_err());
        let twice = std::fs::read_to_string(&file).expect("the file").replace(&hash(&ann)[..PART], &hash(&bob)[..PART]);
        std::fs::write(dir.join("twice"), twice).expect("written");
        assert!(remove_hash(&dir.join("twice"), &hash(&bob)[..PART]).expect_err("two").contains("2 tokens"));

        remove_hash(&file, all[1]["hash"].as_str().expect("a hash")).expect("removed");
        let auth = Auth::open(&file).expect("the file reads");
        assert!(auth.check(&ann).is_some() && auth.check(&bob).is_none());
        std::fs::remove_dir_all(&dir).expect("removed");
    }

    #[test]
    fn another_file_of_the_same_length_and_time_is_read() {
        let dir = std::env::temp_dir().join(format!("ng-authz-stamp-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("a folder");
        let (file, other) = (dir.join("tokens"), dir.join("other"));
        let ann = add_token(&file, "ann", "admin", "root", "never", None).expect("a token");
        let bob = add_token(&other, "bob", "admin", "root", "never", None).expect("a token");
        let auth = Auth::open(&file).expect("the file reads");
        assert!(auth.check(&ann).is_some() && auth.check(&bob).is_none());
        let was = std::fs::metadata(&file).expect("the file");
        std::fs::File::options().write(true).open(&other).and_then(|f| f.set_modified(was.modified()?)).expect("the time");
        std::fs::rename(&other, &file).expect("in its place");
        let is = std::fs::metadata(&file).expect("the file");
        assert_eq!((is.len(), is.modified().expect("a time")), (was.len(), was.modified().expect("a time")));
        assert!(auth.check(&ann).is_none() && auth.check(&bob).is_some());
        std::fs::remove_dir_all(&dir).expect("removed");
    }
}
