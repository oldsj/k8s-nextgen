//! Declared files stored once (ADR 0008, ADR 0022; design.md, "Workload unit"). A person declares
//! a file's bytes, as text or as base64. The turn checks them, stores each distinct content once
//! in the changeset's tenant as a `file_content` named by its SHA-256, and puts a reference and
//! the size in the workload in place of the bytes. It does so before the workload is compared
//! with the one stored, so a workload declared again as it was is unchanged. A content goes in
//! the entry that drops its last use.
//!
//! A content is looked for, counted and referred to in the changeset's own tenant only: nothing
//! here reads another tenant's, so no reply can tell that one holds the same bytes.
//!
//! Also what else a workload says that its node must be able to take ([`users`]).

use crate::eval::Values;
use ng_authz::Catalog;
use ng_kinds::{KindDef, SubField, Type, Value, codes, decode, encode};
use ng_model::{FieldId, Fields, Id, Page, Row, State};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashSet};
use std::net::{Ipv4Addr, Ipv6Addr};

/// The kind that holds a content. Only the turn writes one.
pub(crate) const KIND: &str = "file_content";
/// A person's write of a content, or a declared file that names one.
pub(crate) const WRITER: &str = "P0409";

const MAX_FILES: usize = 64;
const MAX_BYTES: usize = 512 << 10;
const MAX_USER: i64 = 2_147_483_647;
/// Where no declared file lands: the sandbox's kernel interfaces and the files the node writes
/// for every instance.
const CLUSTER_PLACES: [&str; 5] = ["/proc", "/sys", "/dev", "/etc/hosts", "/etc/resolv.conf"];
const SECRETS_PLACE: &str = "/run/secrets";
/// The most of each a workload declares. An instance goes to its node in one frame of at most
/// 1 MiB (ADR 0033), and with the limits of `command` with `env` (`eval.rs`), of its files and of
/// each text (the seed), these keep every instance within it.
const MOST: [(&str, usize); 7] =
    [("ports", 256), ("calls", 256), ("outside", 256), ("secrets", 256), ("mounts", 64), ("scratch", 8), ("env", 4096)];
/// Variables a secret's value is never put in, in capitals: the loader, the shell or a language's
/// runtime acts on them, so a value there changes what the process loads or runs. Then whole
/// families of them by how they begin.
const ACTED_ON: [&str; 42] = [
    "PATH", "IFS", "ENV", "BASH_ENV", "SHELLOPTS", "BASHOPTS", "PS4", "PROMPT_COMMAND", "CDPATH", "GLOBIGNORE", "HOME", "SHELL", "USER",
    "LOGNAME", "PWD", "OLDPWD", "TMPDIR", "HOSTNAME", "TERM", "GLIBC_TUNABLES", "GCONV_PATH", "LOCPATH", "NLSPATH", "HOSTALIASES",
    "RESOLV_HOST_CONF", "TZDIR", "PYTHONPATH", "PYTHONHOME", "PYTHONSTARTUP", "PYTHONINSPECT", "NODE_OPTIONS", "NODE_PATH", "PERL5LIB",
    "PERL5OPT", "PERLLIB", "RUBYOPT", "RUBYLIB", "JAVA_TOOL_OPTIONS", "_JAVA_OPTIONS", "JDK_JAVA_OPTIONS", "CLASSPATH", "GODEBUG",
];
const ACTED_ON_FAMILIES: [&str; 4] = ["LD_", "DYLD_", "BASH_FUNC_", "MALLOC_"];
/// Where no instance connects by an address, and why.
const NOWHERE: [(Ipv4Addr, u32, &str); 5] = [
    (Ipv4Addr::new(0, 0, 0, 0), 8, "this network"),
    (Ipv4Addr::new(127, 0, 0, 0), 8, "loopback"),
    (Ipv4Addr::new(169, 254, 0, 0), 16, "link-local, where cloud metadata services listen"),
    (Ipv4Addr::new(224, 0, 0, 0), 4, "multicast"),
    (Ipv4Addr::new(240, 0, 0, 0), 4, "reserved and broadcast"),
];
/// A content is up to 700 KB, so the tenant's are read a few at a time to be counted.
const COUNT_PAGE: u32 = 32;

/// One declared content, in the form its declaration gave.
pub(crate) struct Content {
    pub name: String,
    sha256: String,
    size: i64,
    base64: bool,
    given: String,
}

/// A refusal of a declaration: its code, the field, the rest of a sentence.
pub(crate) type Refusal = (&'static str, String, String);

/// What a changeset does to the tenant's contents.
pub(crate) struct Settled {
    pub kind: Row,
    pub new: Vec<Content>,
    pub remove: Vec<Row>,
    /// Q0203's object and message, when the changeset passes the tenant's files quota.
    pub over: Option<(String, String)>,
}

type Record = BTreeMap<FieldId, Value>;

pub(crate) fn value<'v>(def: &KindDef, values: &'v Values, name: &str) -> Option<&'v Value> {
    values.get(&def.field(name)?.id).map(|(v, _)| v)
}

/// A field that is a list of records: its sub-fields and its records.
pub(crate) fn records<'v>(def: &'v KindDef, values: &'v Values, name: &str) -> (&'v [SubField], Vec<&'v Record>) {
    let mut subs: &[SubField] = &[];
    if let Some(Type::List { elem }) = def.field(name).map(|f| &f.ty)
        && let Type::Record { fields } = &**elem
    {
        subs = fields;
    }
    let mut out = Vec::new();
    if let Some(Value::List(xs)) = value(def, values, name) {
        for x in xs {
            if let Value::Record(r) = x {
                out.push(r);
            }
        }
    }
    (subs, out)
}

pub(crate) fn sub<'v>(subs: &[SubField], r: &'v Record, name: &str) -> Option<&'v Value> {
    r.get(&subs.iter().find(|s| s.name == name)?.id).filter(|v| **v != Value::Absent)
}

pub(crate) fn text<'v>(subs: &[SubField], r: &'v Record, name: &str) -> Option<&'v str> {
    if let Some(Value::Str(s)) = sub(subs, r, name) { Some(s) } else { None }
}

/// The bytes a file declares, or the sub-field at fault and why.
fn bytes(subs: &[SubField], r: &Record) -> Result<Vec<u8>, (&'static str, &'static str)> {
    match (text(subs, r, "text"), text(subs, r, "base64")) {
        (Some(_), Some(_)) => Err(("text", "both text and base64 are set; a file has one")),
        (None, None) => Err(("text", "neither text nor base64 is set; a file has one")),
        (Some(t), None) => Ok(t.as_bytes().to_vec()),
        (None, Some(b)) => unbase64(b).ok_or(("base64", "its base64 does not decode")),
    }
}

/// Whether `p` is `dir` or below it.
fn within(p: &str, dir: &str) -> bool {
    p.strip_prefix(dir).is_some_and(|rest| rest.is_empty() || rest.starts_with('/'))
}

/// Why a path is not one inside an instance, below its root.
fn form_fault(p: &str) -> Option<String> {
    if p.chars().any(|c| c.is_ascii_control()) {
        return Some("the path holds a control character".into());
    }
    let plain = p.strip_prefix('/').is_some_and(|rest| rest.split('/').all(|c| !matches!(c, "" | "." | "..")));
    (!plain).then(|| format!("path {p:?} is not an absolute path in its plain form, below /"))
}

/// Why nothing a workload declares can be at a path.
fn place_fault(p: &str) -> Option<String> {
    let filled = || CLUSTER_PLACES.iter().find(|c| within(p, c)).map(|c| format!("path {p} is at or below {c}, which the node fills for every instance"));
    form_fault(p).or_else(filled)
}

/// Why a file or a volume cannot land at a path, whatever else the workload declares.
fn path_fault(p: &str) -> Option<String> {
    let secrets = || (within(p, SECRETS_PLACE) || within(SECRETS_PLACE, p)).then(|| format!("path {p} is at, below or above {SECRETS_PLACE}, the secrets' place"));
    place_fault(p).or_else(secrets)
}

/// Why a text is no variable's name, whoever sets it. One that an image reads may have a dot or a
/// hyphen in it, so `env` takes those.
fn begin_fault(name: &str) -> Option<String> {
    let begins = name.starts_with(|c: char| c.is_ascii_alphabetic() || c == '_');
    (!begins).then(|| format!("{name:?} is not a variable's name, which begins with a letter or an underscore"))
}

/// Why a secret's value cannot be put in a variable.
pub(crate) fn variable_fault(name: &str) -> Option<String> {
    if let Some(why) = begin_fault(name) {
        return Some(why);
    }
    if !name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_') {
        return Some(format!("{name:?} is not a name for a variable that has a secret's value: letters, digits and underscores"));
    }
    let up = name.to_ascii_uppercase();
    let acted_on = ACTED_ON.contains(&up.as_str()) || ACTED_ON_FAMILIES.iter().any(|f| up.starts_with(f));
    acted_on.then(|| format!("variable {name} is one the loader, the shell or a language's runtime acts on, and a secret's value is not put in it"))
}

/// Why a destination is none a node can let an instance reach: a name of two labels or more, an
/// IPv4 address or prefix, or `internet`, each in its one form.
fn destination_fault(d: &str) -> Option<String> {
    if d == "internet" {
        return None;
    }
    let (address, length) = d.split_once('/').map_or((d, None), |(a, l)| (a, Some(l)));
    if address.parse::<Ipv6Addr>().is_ok() {
        return Some(format!("{d}: only IPv4 is reached outside the cluster"));
    }
    if let Ok(a) = address.parse::<Ipv4Addr>() {
        let bits = length.map_or(Some(32), |l| l.parse::<u32>().ok().filter(|n| *n <= 32 && n.to_string() == l));
        let Some(bits) = bits else { return Some(format!("{d}: a prefix's length is 0 to 32")) };
        let mask = |bits: u32| u32::MAX.checked_shl(32 - bits).unwrap_or(0);
        if bits == 0 {
            return Some(format!("{d}: for any public address write internet; a length of 0 would reach private networks too"));
        }
        if a.to_bits() & !mask(bits) != 0 {
            return Some(format!("{d}: the address has bits set past its length; write {}/{bits}", Ipv4Addr::from_bits(a.to_bits() & mask(bits))));
        }
        let of = NOWHERE.iter().find(|(n, l, _)| (a.to_bits() ^ n.to_bits()) & mask(bits.min(*l)) == 0);
        return of.map(|(n, l, why)| format!("{d} meets {n}/{l} ({why}), which no instance reaches"));
    }
    let label = |l: &str| (1..=63).contains(&l.len()) && l.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-') && !l.starts_with('-') && !l.ends_with('-');
    let name = length.is_none() && d.len() <= 253 && d.contains('.') && d.split('.').all(label);
    (!name).then(|| format!("{d:?} is not a DNS name of two labels or more in lowercase, an IPv4 address or prefix, or internet"))
}

/// Checks a workload's declared files as the person wrote them: everything the node would
/// refuse, and a reference to a content or a size, which are the turn's to write.
pub(crate) fn check(def: &KindDef, values: &Values) -> Vec<Refusal> {
    let (subs, files) = records(def, values, "files");
    let mut out: Vec<Refusal> = Vec::new();
    if files.len() > MAX_FILES {
        out.push((codes::RANGE, "files".into(), format!("{} files; a workload declares at most {MAX_FILES}", files.len())));
        return out;
    }
    let (msubs, mounts) = records(def, values, "mounts");
    let (ssubs, secrets) = records(def, values, "secrets");
    let mut taken: Vec<(String, String)> = Vec::new();
    taken.extend(mounts.iter().filter_map(|m| Some(("a volume's mount".to_owned(), text(msubs, m, "path")?.to_owned()))));
    taken.extend(
        secrets
            .iter()
            .filter(|s| text(ssubs, s, "deliver") != Some("environment"))
            .filter_map(|s| Some(("a secret".to_owned(), text(ssubs, s, "path").filter(|p| !p.is_empty())?.to_owned()))),
    );
    let mut total = 0;
    for (i, f) in files.iter().enumerate() {
        let mut range = |field: &str, msg: String| out.push((codes::RANGE, format!("files[{i}].{field}"), msg));
        let path = text(subs, f, "path").unwrap_or_default();
        if let Some(why) = path_fault(path) {
            range("path", why);
        } else {
            for (what, other) in taken.iter().filter(|(_, o)| within(path, o) || within(o, path)) {
                range("path", format!("path {path} is at, beneath or above {what} at {other}"));
            }
            taken.push((format!("files[{i}]"), path.to_owned()));
        }
        let mode = text(subs, f, "mode").unwrap_or_default().as_bytes();
        if mode.len() != 4 || mode[0] != b'0' || !mode[1..].iter().all(|c| matches!(c, b'0' | b'1' | b'4' | b'5')) {
            range("mode", "a declared file is read-only: its mode is 0 and three octal digits with read and execute bits only, such as 0444 or 0555".into());
        }
        if let Some(Value::Int(u)) = sub(subs, f, "user")
            && *u > MAX_USER
        {
            range("user", format!("user {u} is not a user the node takes (0 to {MAX_USER}); leave it out for the process's own"));
        }
        let mut named = false;
        for field in ["content", "size"] {
            if sub(subs, f, field).is_some() {
                named = true;
                out.push((WRITER, format!("files[{i}].{field}"), format!("a declared file's {field} is set when its text or base64 is stored, never by a person")));
            }
        }
        match bytes(subs, f) {
            Ok(b) => total += b.len(),
            Err((field, why)) if !named => out.push((codes::RANGE, format!("files[{i}].{field}"), why.into())),
            Err(_) => {}
        }
    }
    if total > MAX_BYTES {
        out.push((codes::RANGE, "files".into(), format!("the files hold {total} bytes in all once decoded; a workload's hold at most {MAX_BYTES}")));
    }
    out
}

/// Checks what a workload says beside its declared files that its node must be able to take: how
/// much of it there is, the users it names, and where its volumes, its secrets and its scratch
/// folders go and what it reaches. A placement copies these from its workload, and one that
/// cannot be sent to a node runs nothing, so they are refused here.
pub(crate) fn users(def: &KindDef, values: &Values) -> Vec<Refusal> {
    let held = |name| match value(def, values, name) {
        Some(Value::List(l)) => l.len(),
        Some(Value::Map(m)) => m.len(),
        Some(Value::Absent | Value::Int(_) | Value::Bool(_) | Value::Str(_) | Value::Record(_)) | None => 0,
    };
    let mut out: Vec<Refusal> = Vec::new();
    for (name, most) in MOST {
        if held(name) > most {
            out.push((codes::RANGE, name.into(), format!("{} of them; a workload declares at most {most}", held(name))));
        }
    }
    // What follows compares each with every other.
    if out.is_empty() {
        out.extend(places(def, values));
        out.extend(secrets_to(def, values));
        out.extend(outside(def, values));
    }
    if let Some(Value::Map(env)) = value(def, values, "env") {
        out.extend(env.keys().filter_map(|name| Some((codes::NAME, "env".into(), begin_fault(name)?))));
    }
    let number = |s: &str| s.len() <= 10 && s.bytes().all(|b| b.is_ascii_digit()) && s.parse::<i64>().is_ok_and(|n| n <= MAX_USER);
    if let Some(Value::Str(u)) = value(def, values, "user")
        && !u.is_empty()
        && !u.split_once(':').map_or(number(u), |(uid, gid)| number(uid) && number(gid))
    {
        out.push((codes::RANGE, "user".into(), format!(
            "user {u:?} is not a user the node takes: write UID or UID:GID, as numbers up to {MAX_USER}, such as 1000 or 1000:1000. A name is resolved only from the image's own config: leave user out to run as the user the image names"
        )));
    }
    let (subs, secrets) = records(def, values, "secrets");
    for (i, s) in secrets.iter().enumerate() {
        if let Some(Value::Int(u)) = sub(subs, s, "user")
            && *u > MAX_USER
        {
            out.push((codes::RANGE, format!("secrets[{i}].user"), format!("user {u} is not a user the node takes (0 to {MAX_USER}); leave it out for the process's own")));
        }
    }
    out
}

/// Where the volumes and the scratch folders go: no two of either at or below one another, and no
/// scratch folder in a volume. A volume may be inside a scratch folder, and so may the secrets,
/// as with `scratch: ["/run"]`. A path that is refused is compared with none after it.
fn places(def: &KindDef, values: &Values) -> Vec<Refusal> {
    let mut out: Vec<Refusal> = Vec::new();
    let (subs, mounts) = records(def, values, "mounts");
    let mut volumes: Vec<&str> = Vec::new();
    for (i, m) in mounts.iter().enumerate() {
        let p = text(subs, m, "path").unwrap_or_default();
        let met = || volumes.iter().find(|o| within(p, o) || within(o, p)).map(|o| format!("path {p} is at, beneath or above another volume's at {o}"));
        match path_fault(p).or_else(met) {
            Some(why) => out.push((codes::RANGE, format!("mounts[{i}].path"), why)),
            None => volumes.push(p),
        }
    }
    let mut folders: Vec<&str> = Vec::new();
    let scratch = if let Some(Value::List(l)) = value(def, values, "scratch") { l.as_slice() } else { &[] };
    for (i, s) in scratch.iter().enumerate() {
        let Value::Str(p) = s else { continue };
        let secrets = || within(p, SECRETS_PLACE).then(|| format!("path {p} is at or below {SECRETS_PLACE}, the secrets' place"));
        let volume = || volumes.iter().find(|v| within(p, v)).map(|v| format!("path {p} is in the volume at {v}"));
        let met = || folders.iter().find(|o| within(p, o) || within(o, p)).map(|o| format!("path {p} is at, beneath or above another scratch folder at {o}"));
        match place_fault(p).or_else(secrets).or_else(volume).or_else(met) {
            Some(why) => out.push((codes::RANGE, format!("scratch[{i}]"), why)),
            None => folders.push(p),
        }
    }
    out
}

/// How a workload's secrets reach it: a file below the secrets' place that nobody writes, or a
/// variable that nothing but the application reads.
fn secrets_to(def: &KindDef, values: &Values) -> Vec<Refusal> {
    let mut out: Vec<Refusal> = Vec::new();
    let (subs, secrets) = records(def, values, "secrets");
    let (mut paths, mut variables): (Vec<&str>, Vec<&str>) = (Vec::new(), Vec::new());
    let mut versions: BTreeMap<&str, Option<&Value>> = BTreeMap::new();
    for (i, s) in secrets.iter().enumerate() {
        let given = |name: &str| text(subs, s, name).filter(|t| !t.is_empty());
        let mut bad = |field: &str, why: String| out.push((codes::RANGE, format!("secrets[{i}].{field}"), why));
        let secret = given("secret").unwrap_or_default();
        let version = sub(subs, s, "version");
        if *versions.entry(secret).or_insert(version) != version {
            bad("version", format!("secret {secret} is named twice with different versions; a workload runs one version of a secret"));
        }
        // In a whole secret's folder a field is a file's name.
        if given("field").is_some_and(|f| f == "." || f == ".." || f.chars().any(|c| c == '/' || c.is_ascii_control())) {
            bad("field", "a field's name is a file's name: no slash or control character is in it".into());
        }
        if given("deliver") == Some("environment") {
            if given("path").is_some() {
                bad("path", "a secret delivered to the environment has no path".into());
            }
            let name = match (given("field"), given("variable")) {
                (None, Some(_)) => {
                    bad("variable", "a whole secret becomes a variable for each field, named as the field: name a field, or leave variable out".into());
                    continue;
                }
                (None, None) => continue,
                (Some(field), variable) => variable.unwrap_or(field),
            };
            let twice = || variables.contains(&name).then(|| format!("variable {name} is set from two secrets' fields"));
            match variable_fault(name).or_else(twice) {
                Some(why) => bad("variable", why),
                None => variables.push(name),
            }
            continue;
        }
        if given("variable").is_some() {
            bad("variable", "a secret delivered as a file has no variable".into());
        }
        if !matches!(given("mode"), Some("0400" | "0440" | "0444")) {
            bad("mode", "a secret's file is never written or run: its mode is 0400, 0440 or 0444".into());
        }
        let p = given("path").unwrap_or_default();
        let below = || (!within(p, SECRETS_PLACE) || p == SECRETS_PLACE).then(|| format!("path {p} is not below {SECRETS_PLACE}/, the one place secrets are put"));
        let met = || paths.iter().find(|o| within(p, o) || within(o, p)).map(|o| format!("path {p} is at, beneath or above another secret's at {o}"));
        match form_fault(p).or_else(below).or_else(met) {
            Some(why) => bad("path", why),
            None => paths.push(p),
        }
    }
    out
}

/// What a workload reaches outside the cluster: each destination once for a port.
fn outside(def: &KindDef, values: &Values) -> Vec<Refusal> {
    let mut out: Vec<Refusal> = Vec::new();
    let (subs, all) = records(def, values, "outside");
    let mut seen = HashSet::new();
    for (i, o) in all.iter().enumerate() {
        let d = text(subs, o, "destination").unwrap_or_default();
        let port = if let Some(Value::Int(n)) = sub(subs, o, "port") { *n } else { 0 };
        let twice = || (!seen.insert((d.strip_suffix("/32").unwrap_or(d), port))).then(|| format!("{d} port {port} is named twice"));
        out.extend(destination_fault(d).or_else(twice).map(|why| (codes::RANGE, format!("outside[{i}].destination"), why)));
    }
    out
}

/// Puts a reference and a size in each checked file in place of its bytes, and gives the
/// contents, one for each file.
pub(crate) fn refer(def: &KindDef, values: &mut Values) -> Result<Vec<Content>, String> {
    let (subs, files) = records(def, values, "files");
    if files.is_empty() {
        return Ok(Vec::new());
    }
    let id = |name: &str| subs.iter().find(|s| s.name == name).map(|s| s.id).ok_or_else(|| format!("a declared file has no sub-field {name}"));
    let (content, size, plain, coded) = (id("content")?, id("size")?, id("text")?, id("base64")?);
    let mut contents = Vec::new();
    let mut stored = Vec::new();
    for f in files {
        let b = bytes(subs, f).map_err(|(_, why)| why.to_owned())?;
        let digest: [u8; 32] = Sha256::digest(&b).into();
        let base64 = text(subs, f, "base64");
        let c = Content {
            name: base32(&digest),
            sha256: digest.iter().map(|x| format!("{x:02x}")).collect(),
            size: i64::try_from(b.len()).map_err(|_| "a file's size")?,
            base64: base64.is_some(),
            given: base64.or(text(subs, f, "text")).unwrap_or_default().to_owned(),
        };
        let mut r = f.clone();
        r.insert(plain, Value::Absent);
        r.insert(coded, Value::Absent);
        r.insert(content, Value::Str(c.name.clone()));
        r.insert(size, Value::Int(c.size));
        stored.push(Value::Record(r));
        contents.push(c);
    }
    let field = def.field("files").ok_or("a workload has no files")?.id;
    if let Some((v, _)) = values.get_mut(&field) {
        *v = Value::List(stored);
    }
    Ok(contents)
}

/// The values of the object that holds a content.
pub(crate) fn object(def: &KindDef, c: &Content) -> Values {
    let of = |name: &str| match name {
        "sha256" => Value::Str(c.sha256.clone()),
        "size" => Value::Int(c.size),
        "text" if !c.base64 => Value::Str(c.given.clone()),
        "base64" if c.base64 => Value::Str(c.given.clone()),
        "text" | "base64" => Value::Str(String::new()),
        _ => Value::Absent,
    };
    def.fields.iter().map(|f| (f.id, (of(&f.name), false))).collect()
}

/// What a content's tombstone sets: its bytes emptied, so that its last revision does not hold
/// them a second time in history.
pub(crate) fn emptied(def: &KindDef) -> Fields {
    ["text", "base64"].iter().filter_map(|n| def.field(n)).map(|f| (f.id, encode(&Value::Str(String::new())))).collect()
}

fn size_of(def: &KindDef, row: &Row) -> i64 {
    let raw = def.field("size").and_then(|f| row.fields.get(&f.id));
    if let Some(Ok(Value::Int(n))) = raw.map(decode) { n } else { 0 }
}

/// Settles the tenant's contents after a changeset. `declared` is each file's content with its
/// workload, `used` the names of the contents the changeset's puts refer to, and `moved` the
/// objects it updates or deletes: their stored references no longer count. An object the
/// changeset repeats as it is, or does not name, still holds what it refers to in the store.
pub(crate) fn settle(c: &Catalog<'_>, tenant: Id, declared: Vec<(String, Content)>, used: &HashSet<String>, moved: &HashSet<Id>) -> Result<Settled, String> {
    let rd = |e| format!("the store's read failed: {e:?}");
    let kind = c.kind_row(c.root, KIND)?.ok_or("there is no file_content kind")?;
    let def = c.def(&kind)?;
    let mut new: Vec<Content> = Vec::new();
    let mut first = None;
    let mut looked: HashSet<String> = HashSet::new();
    for (workload, content) in declared {
        if !looked.insert(content.name.clone()) || c.find(tenant, kind.id, &content.name)?.is_some() {
            continue;
        }
        first.get_or_insert(workload);
        new.push(content);
    }
    let mut remove: Vec<Row> = Vec::new();
    // Each content is judged once: a thousand workloads may each use one 64 times, and whether
    // another still does is a read of all its uses.
    let mut judged: HashSet<Id> = HashSet::new();
    for from in moved {
        for r in c.reader().refs_from(*from).map_err(rd)? {
            let Some(id) = r.r.target.filter(|_| r.r.kind == kind.id) else { continue };
            if !judged.insert(id) || used.contains(&r.r.name) || held(c, id, moved)? {
                continue;
            }
            remove.extend(c.get(id)?.filter(|x| x.state == State::Live));
        }
    }
    // `moved` has no order; the entry's rows have one.
    remove.sort_by(|a, b| a.name.cmp(&b.name));

    let mut over = None;
    if let Some(workload) = first {
        let quota = quota(c, tenant)?;
        let added: i64 = new.iter().map(|n| n.size).sum();
        let removed: i64 = remove.iter().map(|r| size_of(&def, r)).sum();
        let mut held = 0;
        let mut after = None;
        loop {
            let p = c.reader().list(tenant, kind.id, Page { after: after.take(), limit: COUNT_PAGE }).map_err(rd)?;
            held += p.items.iter().filter(|r| r.state == State::Live).map(|r| size_of(&def, r)).sum::<i64>();
            match p.next {
                Some(n) => after = Some(n),
                None => break,
            }
        }
        if added > 0 && held + added - removed > quota {
            let path = c.tenant_path(tenant)?;
            let msg = format!("tenant {path} has a files quota of {quota} bytes and holds {held}, and this changeset stores {added} more and removes {removed}");
            over = Some((workload, msg));
        }
    }
    Ok(Settled { kind, new, remove, over })
}

/// Whether an object the changeset does not move refers to a content.
fn held(c: &Catalog<'_>, id: Id, moved: &HashSet<Id>) -> Result<bool, String> {
    let mut after = None;
    loop {
        let p = c.reader().refs_to(id, Page { after: after.take(), limit: 0 }).map_err(|e| format!("the store's read failed: {e:?}"))?;
        if p.items.iter().any(|r| !moved.contains(&r.from)) {
            return Ok(true);
        }
        match p.next {
            Some(n) => after = Some(n),
            None => return Ok(false),
        }
    }
}

/// A tenant's files quota. It bounds that tenant alone: neither those above it nor below. The
/// values of its secrets are held to it too, counted apart (`secrets.rs`).
pub(crate) fn quota(c: &Catalog<'_>, tenant: Id) -> Result<i64, String> {
    let row = c.get(tenant)?.ok_or("the tenant is missing")?;
    let (_, def) = c.kind_of(&row)?;
    for (_, name, v) in Catalog::values(&def, &row) {
        if let ("files", Value::Int(n)) = (name.as_str(), v) {
            return Ok(n);
        }
    }
    Err("a tenant has no files quota".into())
}

/// The bytes of a stored content, from the one of its two fields that has them. None: its base64
/// is none, which admission did not write.
pub fn content_bytes(text: &str, base64: &str) -> Option<Vec<u8>> {
    if base64.is_empty() { Some(text.as_bytes().to_vec()) } else { unbase64(base64) }
}

/// Lower-case base32 with no padding (RFC 4648): a SHA-256 is 52 characters, a valid name.
fn base32(b: &[u8]) -> String {
    let mut out = String::new();
    let (mut acc, mut bits) = (0u32, 0);
    let digit = |v: u32| char::from(b"abcdefghijklmnopqrstuvwxyz234567"[(v & 31) as usize]);
    for x in b {
        acc = (acc << 8 | u32::from(*x)) & 0xfff;
        bits += 8;
        while bits >= 5 {
            bits -= 5;
            out.push(digit(acc >> bits));
        }
    }
    if bits > 0 {
        out.push(digit(acc << (5 - bits)));
    }
    out
}

/// Standard base64 (RFC 4648) with its padding, line breaks ignored. Anything but the one
/// encoding of some bytes is refused.
pub(crate) fn unbase64(s: &str) -> Option<Vec<u8>> {
    let b: Vec<u8> = s.bytes().filter(|c| !matches!(c, b'\r' | b'\n')).collect();
    if !b.len().is_multiple_of(4) {
        return None;
    }
    let pad = b.iter().rev().take_while(|c| **c == b'=').count();
    if pad > 2 {
        return None;
    }
    let mut out = Vec::with_capacity(b.len() / 4 * 3);
    let (mut acc, mut bits) = (0u32, 0);
    for c in &b[..b.len() - pad] {
        let v = match c {
            b'A'..=b'Z' => c - b'A',
            b'a'..=b'z' => c - b'a' + 26,
            b'0'..=b'9' => c - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            _ => return None,
        };
        acc = (acc << 6 | u32::from(v)) & 0x3fff;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((acc >> bits & 0xff) as u8);
        }
    }
    (acc & ((1 << bits) - 1) == 0).then_some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base64_is_one_encoding() {
        assert_eq!(unbase64("aGVs\nbG8K"), Some(b"hello\n".to_vec()));
        assert_eq!(unbase64("eA=="), Some(b"x".to_vec()));
        assert_eq!(unbase64("eHk="), Some(b"xy".to_vec()));
        assert_eq!(unbase64(""), Some(Vec::new()));
        // No padding, bits left over, padding inside, too much padding, another alphabet.
        for bad in ["eA", "eB==", "eA==eA==", "e===", "====", "e-_="] {
            assert_eq!(unbase64(bad), None, "{bad}");
        }
    }

    /// The cap on a workload's files, which no conformance case checks for its size.
    #[test]
    fn files_total_at_the_cap_and_one_past() {
        let seed = ng_kinds::seed().expect("seed");
        let def = &seed.kind("workload").expect("workload").def;
        let f = def.field("files").expect("files");
        let half = "x".repeat(MAX_BYTES / 2);
        let refused = |extra: &str| {
            let files = serde_json::json!([{"path": "/a", "text": half}, {"path": "/b", "text": format!("{half}{extra}")}]);
            let v = ng_kinds::convert(&f.ty, &files).expect("files");
            check(def, &Values::from([(f.id, (v, false))])).len()
        };
        assert_eq!((refused(""), refused("x")), (0, 1));
    }
}
