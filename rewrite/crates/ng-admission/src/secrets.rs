//! Secrets in a turn (ADR 0029): the next version of a secret, the objects that move to it, a
//! version destroyed, and which version each object that reads a secret has.
//!
//! No value comes here. A change is judged by the names of its fields and by how long each value
//! is; who keeps the values answers for the versions that are there ([`Vault`]), and seals a new
//! one once the turn has judged it and before its entry is written ([`Sealer`]).

use crate::decide::{self, Refused};
use crate::eval::{MAX_CHANGES, MAX_HELD, MAX_REFS, ROW, Rejection, Values};
use crate::files::{self, Refusal, records, sub, text, value, variable_fault};
use crate::registry;
use crate::shapes;
use ng_authz::{Actor, Catalog};
use ng_kinds::{KindDef, Value, Written, codes, display, encode};
use ng_model::{Class, Fields, Id, Op, Page, Paged, RefRow, Row, RowOp, State};
use ng_storeapi::ReadError;
use serde_json::{Map, Value as Json, json};
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::pin::Pin;
use std::rc::Rc;
use std::sync::Arc;

pub(crate) const KIND: &str = "secret";
/// What records the version an object reads, by the secret's name. Only the turn writes it.
const VERSIONS: &str = "secret_versions";

const NO_SECRET: &str = "P0501";
const NO_FIELD: &str = "P0502";
const NO_VERSION: &str = "P0503";
const RECORDED: &str = "P0505";
const IN_USE: &str = "P0506";
const OWN: &str = "P0507";
const THEIRS: &str = "P0407";
const WRITER: &str = "P0401";
const SIZE: &str = "P0603";
const COUNT: &str = "P0602";
const QUOTA: &str = "Q0203";
/// More than a node is given for one instance, as for a `command` and `env` that are too large.
const START: &str = "P0111";

const MAX_FIELD: usize = 64 << 10;
const MAX_VERSION: usize = 256 << 10;
const MAX_FIELDS: usize = 64;
/// The most versions of a secret that hold a value.
const MAX_VERSIONS: usize = 256;
/// How many destroyed versions a secret still names, the newest.
const DESTROYED_KEPT: usize = 64;
/// The most a workload's variables take that come from secrets, with their names.
const MAX_VARIABLES: usize = 256 << 10;
/// The most that one execution's secrets take of the memory its node keeps them in. With `command`
/// and `env` (`MAX_START`), which are there three times too, an execution takes at most 2 MiB.
const MAX_ON_NODE: usize = 1 << 20;
/// What a node's copy of a registry's login may take. A workload that names a registry is charged all
/// of it, so a new password, which reaches the instances that run, takes none of them past what
/// they were judged by.
const MAX_LOGIN: usize = 40 << 10;
const PAGE: usize = 4096;
/// The key that gateways sign the cookies of sign-ins with.
pub const SIGN_IN_KEY: &str = "sign-in-key";
/// The secrets that the control plane's own controllers make, in the root.
const OWN_NAMES: [(&str, &str); 2] = [(SIGN_IN_KEY, "sign-in"), ("acme-account", "certificates")];
const OWN_FAMILIES: [(&str, &str); 2] = [("tls-", "certificates"), ("acme-account-", "certificates")];

/// What a turn knows of a field's value.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Field {
    pub name: String,
    pub bytes: usize,
    /// How long it is in JSON, as a variable. None: it is no text, or has a zero byte in it, and no
    /// variable holds it.
    pub variable: Option<usize>,
    #[cfg(feature = "break-value")]
    pub value: String,
}

impl Field {
    pub fn of(name: &str, value: &[u8]) -> Field {
        let text = std::str::from_utf8(value).ok().filter(|t| !t.contains('\0'));
        Field {
            name: name.to_owned(),
            bytes: value.len(),
            variable: text.map(|t| as_runsc_writes(&json!(t).to_string()) - 2),
            #[cfg(feature = "break-value")]
            value: String::from_utf8_lossy(value).into_owned(),
        }
    }
}

/// How long JSON is as `runsc` writes it, which is Go's way: more characters are escaped there
/// than have to be.
pub(crate) fn as_runsc_writes(json: &str) -> usize {
    let more = |c: char| match c {
        '<' | '>' | '&' => 5,
        '\u{2028}' | '\u{2029}' => 3,
        _ => 0,
    };
    json.len() + json.chars().map(more).sum::<usize>()
}

/// Who keeps the values. A turn asks it what is there, and never for a value.
pub trait Vault: Send + Sync {
    /// The highest number a version of a secret was ever kept under. 0: none was.
    fn highest(&self, secret: Id) -> u64;
    /// The fields of a version. None: it is not there, or does not open.
    fn fields(&self, secret: Id, version: u64) -> Option<Arc<[Field]>>;
    /// What the versions of a tenant's secrets take that the store names.
    fn bytes(&self, tenant: Id) -> u64;
    /// Every version there is.
    fn versions(&self) -> Vec<(Id, u64)>;
    /// The store names this version.
    fn recorded(&self, secret: Id, version: u64);
    /// Removes a version that the store has recorded as destroyed, or every version of a secret it
    /// has recorded as deleted. Their numbers are not used again.
    fn remove(&self, secret: Id, version: Option<u64>) -> Result<(), String>;
    /// Removes a version that was sealed for an entry the store has answered was not written. Its
    /// number stays taken, unless the entry was to make the secret too: then its identity is nobody's.
    fn unwritten(&self, made: &Made) -> Result<(), String>;
    /// Makes the value of a controller's own secret and keeps it as a [`Sealer`] does. Nobody is
    /// given it here.
    fn make<'a>(&'a self, made: &'a Made, own: &'a Own, by: &'a str) -> Sealing<'a>;
}

/// A version of a controller's own secret, which its decision has made (ADR 0029). The name is one
/// that is kept for the controller ([`own_secret`]).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Own {
    pub name: String,
    /// The one field it has.
    pub field: String,
    pub make: Make,
    /// The earlier versions that something still uses. Every other is destroyed in the same entry:
    /// nobody else ever ends one.
    pub used: Vec<u64>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Make {
    /// A P-256 key that signs, as PKCS #8.
    SigningKey,
    /// 32 random bytes.
    Bytes32,
}

impl Make {
    /// How long it is at most.
    fn bytes(self) -> u64 {
        match self {
            Make::SigningKey => 160,
            Make::Bytes32 => 32,
        }
    }
}

/// Where no values are kept: no version is there.
pub(crate) struct NoVault;

impl Vault for NoVault {
    fn highest(&self, _: Id) -> u64 {
        0
    }
    fn fields(&self, _: Id, _: u64) -> Option<Arc<[Field]>> {
        None
    }
    fn bytes(&self, _: Id) -> u64 {
        0
    }
    fn versions(&self) -> Vec<(Id, u64)> {
        Vec::new()
    }
    fn recorded(&self, _: Id, _: u64) {}
    fn remove(&self, _: Id, _: Option<u64>) -> Result<(), String> {
        Ok(())
    }
    fn unwritten(&self, _: &Made) -> Result<(), String> {
        Ok(())
    }
    fn make<'a>(&'a self, _: &'a Made, _: &'a Own, _: &'a str) -> Sealing<'a> {
        Box::pin(async { Err("no values are kept here".to_owned()) })
    }
}

/// A version a turn has judged, to be sealed before its entry is written.
#[derive(Clone, Debug)]
pub struct Made {
    pub tenant: Id,
    pub secret: Id,
    pub version: u64,
    /// The version whose value some fields keep, and those fields. 0: the change makes the secret.
    pub before: u64,
    pub carried: Vec<String>,
    /// Whether the same turn sealed the same values under this number before, for an entry that was
    /// not written.
    pub again: bool,
}

/// The end of a [`Sealer::seal`]. Err: why nothing of the version is kept.
pub type Sealing<'a> = Pin<Box<dyn Future<Output = Result<(), String>> + Send + 'a>>;

/// Holds the values of one change.
pub trait Sealer: Send + Sync {
    /// Keeps the version for good, or nothing of it. The turn waits for it, and no other write
    /// passes meanwhile: where several members hold the store, most of them are to have the value
    /// before an entry names it.
    fn seal<'a>(&'a self, made: &'a Made) -> Sealing<'a>;
}

/// A change of a secret as a turn judges it.
pub struct SecretAsk<'v> {
    pub tenant: String,
    pub name: String,
    pub request_id: String,
    /// Tells this request from another of the same ID, and nobody what its values are.
    pub content: [u8; 32],
    pub set: Vec<Field>,
    pub generate: Vec<Field>,
    pub unset: Vec<String>,
    pub imported: bool,
    pub stage: bool,
    pub destroy: Option<u64>,
    pub sealer: &'v dyn Sealer,
}

impl SecretAsk<'_> {
    /// Whether it makes a version. One that names no field moves what reads the secret to its
    /// newest, or destroys a version.
    fn makes(&self) -> bool {
        !(self.set.is_empty() && self.generate.is_empty() && self.unset.is_empty())
    }
}

/// What a change comes to at one read point.
pub(crate) struct Planned {
    name: String,
    /// The secret as it is. None: this change makes it.
    cur: Option<Id>,
    /// The version it makes, moves to or destroys.
    version: u64,
    /// The fields of the version it makes.
    fields: Option<Arc<[Field]>>,
    before: u64,
    carried: Vec<String>,
    again: bool,
    notes: Vec<Json>,
    staged: bool,
    /// Whether what reads the secret moves to the version.
    moves: bool,
    destroys: bool,
    pub changeset: Json,
    pub rejections: Vec<Rejection>,
}

/// What is done with the values once a turn's entry is written, and before it.
#[derive(Default)]
pub(crate) struct After {
    pub made: Option<Made>,
    pub gone: Vec<(Id, Option<u64>)>,
}

impl Planned {
    fn refuse(&mut self, code: &'static str, field: Option<&str>, message: String) {
        self.rejections.push(Rejection { code, object: self.name.clone(), kind: KIND.into(), field: field.map(str::to_owned), message });
    }

    /// The answer to it: a plan's, or the start of an applied one's.
    pub fn answer(&self, plan: Json) -> Json {
        let mut m = Map::new();
        m.insert("version".into(), json!(self.version));
        m.insert("fields".into(), json!(self.notes));
        if self.staged {
            m.insert("staged".into(), json!(true));
        }
        m.insert("plan".into(), plan);
        Json::Object(m)
    }

    /// What is to be sealed, and what goes, given the rows of the changeset.
    pub fn after(&self, tenant: Id, rows: &[RowOp], kind: Id) -> After {
        let secret = self.cur.or_else(|| rows.iter().find(|r| r.kind == kind && r.op == Op::Insert).map(|r| r.id));
        let Some(secret) = secret else { return After::default() };
        After {
            made: self.fields.is_some().then(|| Made { tenant, secret, version: self.version, before: self.before, carried: self.carried.clone(), again: self.again }),
            gone: if self.destroys { vec![(secret, Some(self.version))] } else { Vec::new() },
        }
    }
}

/// The controller that makes the root's secret of a name, if the name is kept for one.
pub fn own_secret(name: &str) -> Option<&'static str> {
    let exact = OWN_NAMES.iter().find(|(n, _)| *n == name);
    exact.or_else(|| OWN_FAMILIES.iter().find(|(n, _)| name.starts_with(n))).map(|(_, by)| *by)
}

fn field_name(name: &str) -> bool {
    let first = |c: char| c.is_ascii_alphabetic() || c == '_';
    name.len() <= 63 && name.starts_with(first) && name.chars().all(|c| first(c) || c.is_ascii_digit() || c == '.' || c == '-')
}

fn read<T>(r: Result<T, ReadError>) -> Result<T, String> {
    r.map_err(|e| format!("the store's read failed: {e:?}"))
}

/// A time as a person reads it, in UTC: `2026-12-23T04:05:06Z`.
pub fn time(ms: i64) -> String {
    let (days, s) = (ms.div_euclid(86_400_000), ms.rem_euclid(86_400_000) / 1000);
    // Days are counted from the first of March of a year that 400 divides, so that a leap day is
    // the last of its year.
    let z = days + 719_468;
    let (era, day) = (z.div_euclid(146_097), z.rem_euclid(146_097));
    let year = (day - day / 1460 + day / 36_524 - day / 146_096) / 365;
    let of_year = day - (365 * year + year / 4 - year / 100);
    let m = (5 * of_year + 2) / 153;
    let (d, month) = (of_year - (153 * m + 2) / 5 + 1, if m < 10 { m + 3 } else { m - 9 });
    let year = year + era * 400 + i64::from(month <= 2);
    format!("{year:04}-{month:02}-{d:02}T{:02}:{:02}:{:02}Z", s / 3600, s / 60 % 60, s % 60)
}

/// A time in the form of [`time`], in milliseconds since 1970. None: it is in another.
pub fn time_ms(text: &str) -> Option<i64> {
    let part = |from: usize, to: usize| text.get(from..to)?.parse::<i64>().ok();
    let (year, month, day) = (part(0, 4)?, part(5, 7)?, part(8, 10)?);
    let (year, month) = if month <= 2 { (year - 1, month + 9) } else { (year, month - 3) };
    let days = 365 * year + year.div_euclid(4) - year.div_euclid(100) + year.div_euclid(400) + (153 * month + 2) / 5 + day - 1 - 719_468;
    let ms = (days * 86_400 + part(11, 13)? * 3600 + part(14, 16)? * 60 + part(17, 19)?) * 1000;
    // One text for each time.
    (time(ms) == text).then_some(ms)
}

/// A secret's versions as its object has them, oldest first.
fn entries(def: &KindDef, row: &Row) -> Vec<Json> {
    let Some(f) = def.field("versions") else { return Vec::new() };
    if let Json::Array(v) = display(&f.ty, &def.read(f, row.fields.get(&f.id))) { v } else { Vec::new() }
}

fn number(e: &Json) -> u64 {
    e["n"].as_u64().unwrap_or(0)
}

fn destroyed(e: &Json) -> bool {
    e["destroyed_at"].as_str().is_some_and(|t| !t.is_empty())
}

fn newest(def: &KindDef, row: &Row) -> u64 {
    let v = def.field("version").map(|f| def.read(f, row.fields.get(&f.id)));
    if let Some(Value::Int(n)) = v { u64::try_from(n).unwrap_or(0) } else { 0 }
}

/// Each reference a page function gives, until `f` answers false.
fn each_ref(mut page: impl FnMut(Page) -> Result<Paged<RefRow>, ReadError>, mut f: impl FnMut(RefRow) -> Result<bool, String>) -> Result<(), String> {
    let mut after = None;
    loop {
        let p = read(page(Page { after: after.take(), limit: 0 }))?;
        for r in p.items {
            if !f(r)? {
                return Ok(());
            }
        }
        match p.next {
            Some(n) => after = Some(n),
            None => return Ok(()),
        }
    }
}

/// The objects that refer to a secret, or wait for its name, each once and live.
fn each_reader(c: &Catalog<'_>, tenant: Id, kind: Id, name: &str, cur: Option<Id>, mut f: impl FnMut(Row) -> Result<bool, String>) -> Result<(), String> {
    let mut seen = BTreeSet::new();
    let page = |p| match cur {
        Some(id) => c.reader().refs_to(id, p),
        None => c.reader().waiting(tenant, kind, name, p),
    };
    each_ref(page, |r| {
        if !seen.insert(r.from) {
            return Ok(true);
        }
        c.get(r.from)?.filter(|row| row.state != State::Retired).map_or(Ok(true), &mut f)
    })
}

/// Judges a change of a secret by itself and writes the changeset it stands for. What it does to
/// the objects that read the secret is judged with the changeset ([`follow`]). `unwritten` is what
/// this turn sealed last, for an entry that was not written.
pub(crate) fn plan(c: &Catalog<'_>, vault: &dyn Vault, tenant: Id, ask: &SecretAsk<'_>, actor: &Actor, ms: i64, unwritten: Option<&Made>) -> Result<Planned, String> {
    let sk = c.kind_row(c.root, KIND)?.ok_or("there is no secret kind")?;
    let cur = c.find(tenant, sk.id, &ask.name)?;
    let def = match &cur {
        Some(row) => c.kind_of(row)?.1,
        None => c.def(&sk)?,
    };
    let (mut versions, latest) = cur.as_ref().map_or((Vec::new(), 0), |row| (entries(&def, row), newest(&def, row)));
    let mut p = Planned {
        name: ask.name.clone(),
        cur: cur.as_ref().map(|r| r.id),
        version: latest,
        fields: None,
        before: latest,
        carried: Vec::new(),
        again: false,
        notes: Vec::new(),
        staged: ask.stage,
        moves: !ask.stage && ask.destroy.is_none(),
        destroys: ask.destroy.is_some(),
        changeset: json!({"changes": []}),
        rejections: Vec::new(),
    };
    let own = if tenant == c.root { own_secret(&ask.name) } else { None };
    if let (Some(by), None) = (own, ask.destroy) {
        p.refuse(OWN, None, format!("the name is kept for the control plane's own secret, which its controller {by} makes: choose another"));
        return Ok(p);
    }
    if let Some(row) = cur.as_ref().filter(|r| r.writer != actor.writer()) {
        let by = c.get(row.writer)?.map(|w| w.name).unwrap_or_default();
        p.refuse(WRITER, None, format!("its writer is {by}"));
        return Ok(p);
    }
    if cur.is_none() && ask.set.is_empty() && ask.generate.is_empty() {
        p.refuse(NO_SECRET, None, "there is no such secret".into());
        return Ok(p);
    }
    if let Some(n) = ask.destroy {
        p.version = n;
        destroy(c, tenant, &sk, &mut p, &mut versions, &json!({"at": time(ms), "by": actor.person()}))?;
        p.changeset = put(&def, &ask.name, latest, cur.as_ref(), versions);
        return Ok(p);
    }
    if !ask.makes() {
        if versions.iter().any(|e| number(e) == latest && destroyed(e)) {
            p.refuse(NO_VERSION, Some("version"), format!("version {latest}, its newest, was destroyed, so nothing moves to it: set the secret again"));
        }
        return Ok(p);
    }

    let had: Vec<String> = versions.iter().find(|e| number(e) == latest).and_then(|e| e["fields"].as_str()).map_or(Vec::new(), names);
    let keeps = |name: &String| !ask.unset.contains(name) && !ask.set.iter().chain(&ask.generate).any(|f| f.name == *name);
    p.carried = had.iter().filter(|n| keeps(n)).cloned().collect();
    let highest = p.cur.map_or(0, |id| vault.highest(id));
    // The same values may have the number this turn gave them: it is no second value, and nobody is
    // shown a number that was skipped because the store moved.
    p.again = highest > latest && unwritten.is_some_and(|m| Some(m.secret) == p.cur && m.version == highest && m.before == latest && m.carried == p.carried);
    p.version = if p.again { highest } else { highest.max(latest) + 1 };
    for name in ask.set.iter().chain(&ask.generate).map(|f| &f.name) {
        if !field_name(name) {
            p.refuse(codes::NAME, Some("keys"), format!("{name:?} is not a field's name: a letter or underscore, then letters, digits, dots, underscores and hyphens, at most 63 bytes"));
        }
    }
    for name in ask.unset.iter().filter(|n| !had.contains(n)) {
        p.refuse(NO_FIELD, Some("keys"), format!("version {latest} has no field {name:?} to leave out"));
    }
    let kept = if p.carried.is_empty() { Vec::new() } else { p.cur.and_then(|id| vault.fields(id, latest)).map_or(Vec::new(), |f| f.to_vec()) };
    let kept: Vec<Field> = kept.into_iter().filter(|f| p.carried.contains(&f.name)).collect();
    if kept.len() != p.carried.len() {
        let why = if versions.iter().any(|e| number(e) == latest && destroyed(e)) { "was destroyed" } else { "is not here (R0501)" };
        let msg = format!("the value of version {latest} {why}, so {} cannot be kept from it: set each again, or unset it", p.carried.join(", "));
        p.refuse(NO_VERSION, Some("keys"), msg);
    }
    let given: usize = ask.set.iter().map(|f| f.bytes).sum();
    let mut all: Vec<Field> = [&ask.set[..], &ask.generate, &kept].concat();
    all.sort_by(|a, b| a.name.cmp(&b.name));
    if all.is_empty() && p.rejections.is_empty() {
        p.refuse(codes::RANGE, Some("keys"), "the version would have no field: delete the secret, or destroy a version".into());
    }
    if all.len() > MAX_FIELDS {
        p.refuse(codes::RANGE, Some("keys"), format!("the version would have {} fields; one has at most {MAX_FIELDS}", all.len()));
    }
    for f in ask.set.iter().filter(|f| f.bytes > MAX_FIELD) {
        p.refuse(codes::RANGE, Some("keys"), format!("field {} has {} bytes; one has at most {MAX_FIELD}", f.name, f.bytes));
    }
    // What is carried is not told apart: the writer of a secret is not shown how long its values are.
    if all.iter().map(|f| f.bytes).sum::<usize>() > MAX_VERSION {
        let with = if given > MAX_VERSION { "" } else { ", and with those kept from the version before it is more than it may be" };
        p.refuse(codes::RANGE, Some("keys"), format!("the fields given have {given} bytes in all{with}; a version has at most {MAX_VERSION}"));
    }
    let held = versions.iter().filter(|e| !destroyed(e)).count();
    if held >= MAX_VERSIONS {
        p.refuse(codes::RANGE, Some("versions"), format!("{held} of its versions hold a value; at most {MAX_VERSIONS} do: destroy some that nothing runs, each with `destroy`"));
    }
    if p.rejections.is_empty() {
        let (quota, held) = (files::quota(c, tenant)?, vault.bytes(tenant));
        if held + all.iter().map(|f| f.bytes as u64).sum::<u64>() > u64::try_from(quota).unwrap_or(0) {
            let msg = format!("the tenant has a files quota of {quota} bytes, which its secrets' values are held to by themselves; they take {held}, and there is no room for this version: destroy versions that nothing runs");
            p.refuse(QUOTA, Some("versions"), msg);
        }
    }
    // One that would answer another writer's waiting reference is refused, or whoever made that
    // object would read a value it was not given (ADR 0029).
    if cur.is_none() {
        each_reader(c, tenant, sk.id, &ask.name, None, |row| {
            if row.writer == actor.writer() {
                return Ok(true);
            }
            let (kind, by) = (c.kind_of(&row)?.0.name, c.get(row.writer)?.map(|w| w.name).unwrap_or_default());
            p.refuse(THEIRS, None, format!("{kind} {} waits for a secret of this name, and {by} wrote it: an object reads only a secret its own writer wrote", row.name));
            Ok(false)
        })?;
    }

    let what = |f: &Field| {
        let set = ask.set.iter().any(|s| s.name == f.name);
        let what = if set { "set" } else if ask.generate.iter().any(|s| s.name == f.name) { "generated" } else { "carried" };
        #[cfg(feature = "break-value")]
        let what = format!("{what} {}", f.value);
        if set { json!({"field": f.name, "what": what, "bytes": f.bytes}) } else { json!({"field": f.name, "what": what}) }
    };
    p.notes = all.iter().map(what).chain(ask.unset.iter().map(|n| json!({"field": n, "what": "removed"}))).collect();
    let how = if ask.imported { "imported" } else if ask.set.is_empty() && !ask.generate.is_empty() { "generated" } else { "set" };
    let keys: Vec<&str> = all.iter().map(|f| f.name.as_str()).collect();
    versions.push(json!({"n": p.version, "by": actor.person(), "agent": actor.agent().unwrap_or_default(), "at": time(ms), "how": how, "fields": keys.join(",")}));
    prune(&mut versions);
    p.changeset = json!({"changes": [{"op": "put", "kind": KIND, "name": ask.name, "fields": {"version": p.version, "keys": keys, "versions": versions}}]});
    p.fields = Some(all.into());
    Ok(p)
}

/// Forgets the oldest of the destroyed versions, past those that are kept to be read.
fn prune(versions: &mut Vec<Json>) {
    let mut left = versions.iter().filter(|e| destroyed(e)).count().saturating_sub(DESTROYED_KEPT);
    versions.retain(|e| !(destroyed(e) && left > 0 && { left -= 1; true }));
}

/// The next version of a controller's own secret, to be made once its entry is judged.
pub(crate) struct OwnVersion {
    /// The secret as it is. None: this makes it.
    pub cur: Option<Row>,
    pub version: u64,
    pub before: u64,
    /// The fields of the secret's object that change.
    pub fields: Map<String, Json>,
    /// The versions that end with this one.
    pub gone: Vec<u64>,
}

/// Judges what a controller has made of its own. A secret that someone else wrote under the name is
/// never taken for the controller's.
pub(crate) fn own_version(c: &Catalog<'_>, vault: &dyn Vault, own: &Own, controller: &str, writer: Id, ms: i64) -> Result<OwnVersion, decide::Refusal> {
    let no = |code, message| Err(decide::Refusal::Rule(Refused { code, message }));
    let Own { name, field, make, used } = own;
    if own_secret(name) != Some(controller) {
        return no(OWN, format!("the name {name:?} is not kept for a secret of the controller {controller}"));
    }
    if !field_name(field) {
        return no(codes::NAME, format!("{field:?} is not a field's name"));
    }
    let sk = c.kind_row(c.root, KIND)?.ok_or_else(|| "there is no secret kind".to_owned())?;
    let cur = c.find(c.root, sk.id, name)?;
    let (mut versions, before) = match &cur {
        Some(row) if row.writer != writer => {
            let by = c.get(row.writer)?.map(|w| w.name).unwrap_or_default();
            return no(decide::WRITER, format!("the secret {name} was written by {by}, and the name is kept for the controller {controller}: it is not used, and has to be deleted before the controller makes its own"));
        }
        Some(row) => {
            let def = c.kind_of(row)?.1;
            (entries(&def, row), newest(&def, row))
        }
        None => (Vec::new(), 0),
    };
    let by = crate::actor_name(controller);
    let mut gone = Vec::new();
    for e in versions.iter_mut().filter(|e| !destroyed(e) && !used.contains(&number(e))) {
        gone.push(number(e));
        e["destroyed_at"] = json!(time(ms));
        e["destroyed_by"] = json!(by);
    }
    let held = versions.iter().filter(|e| !destroyed(e)).count();
    if held >= MAX_VERSIONS {
        return no(codes::RANGE, format!("{held} versions of the secret {name} hold a value; at most {MAX_VERSIONS} do"));
    }
    let (quota, takes) = (files::quota(c, c.root)?, vault.bytes(c.root));
    if takes + make.bytes() > u64::try_from(quota).unwrap_or(0) {
        return no(QUOTA, format!("the root's secrets take {takes} bytes of its files quota of {quota}, and there is no room for a version of {name}"));
    }
    // A number that an entry which was not written had is not given to another value.
    let version = cur.as_ref().map_or(0, |row| vault.highest(row.id)).max(before) + 1;
    versions.push(json!({"n": version, "by": by, "at": time(ms), "how": "generated", "fields": field}));
    prune(&mut versions);
    let fields = Map::from_iter([("version".into(), json!(version)), ("keys".into(), json!([field])), ("versions".into(), json!(versions))]);
    Ok(OwnVersion { cur, version, before, fields, gone })
}

fn names(joined: &str) -> Vec<String> {
    joined.split(',').filter(|n| !n.is_empty()).map(str::to_owned).collect()
}

fn put(def: &KindDef, name: &str, latest: u64, cur: Option<&Row>, versions: Vec<Json>) -> Json {
    let keys = def.field("keys").map(|f| display(&f.ty, &def.read(f, cur.and_then(|r| r.fields.get(&f.id)))));
    json!({"changes": [{"op": "put", "kind": KIND, "name": name, "fields": {"version": latest, "keys": keys, "versions": versions}}]})
}

/// Marks a version destroyed, unless something runs it: an object that is to have it, or an
/// instance that was placed with it and would start again with it.
fn destroy(c: &Catalog<'_>, tenant: Id, sk: &Row, p: &mut Planned, versions: &mut [Json], by: &Json) -> Result<(), String> {
    let n = p.version;
    let Some(e) = versions.iter_mut().find(|e| number(e) == n) else {
        p.refuse(NO_VERSION, Some("versions"), format!("it has no version {n}; its newest is {}", p.before));
        return Ok(());
    };
    if destroyed(e) {
        p.refuse(NO_VERSION, Some("versions"), format!("version {n} was destroyed already, at {}", e["destroyed_at"].as_str().unwrap_or_default()));
        return Ok(());
    }
    e["destroyed_at"] = by["at"].clone();
    e["destroyed_by"] = by["by"].clone();
    let name = p.name.clone();
    each_reader(c, tenant, sk.id, &name, p.cur, |row| {
        let (kind, def) = c.kind_of(&row)?;
        if has(&def, &row).get(&name).and_then(|v| u64::try_from(*v).ok()) == Some(n) {
            let how = if row.class == Class::Declared { "a change of the secret with no field moves it to the newest, or name another version there" } else { "it ends when the instance is replaced" };
            p.refuse(IN_USE, Some("versions"), format!("{} {} runs version {n}: {how}", kind.name, row.name));
        }
        Ok(p.rejections.len() < 10)
    })
}

/// The versions a row records.
fn has(def: &KindDef, row: &Row) -> BTreeMap<String, i64> {
    def.field(VERSIONS).map_or(BTreeMap::new(), |f| versions_in(&def.read(f, row.fields.get(&f.id))))
}

fn versions_in(v: &Value) -> BTreeMap<String, i64> {
    let Value::Map(m) = v else { return BTreeMap::new() };
    m.iter().filter_map(|(k, v)| if let Value::Int(n) = v { Some((k.clone(), *n)) } else { None }).collect()
}

/// How an object is given what it reads.
enum To {
    /// Files in an instance: one at this path, or a folder there with one for each field.
    File(String),
    /// A variable of an instance, named as the field if nothing names it.
    Variable(Option<String>),
    /// The control plane uses it itself.
    Here,
    /// The password a node asks a registry with.
    Login,
}

/// One place in an object that names a secret.
struct Use {
    at: String,
    secret: String,
    /// None: the whole secret.
    field: Option<String>,
    /// The version its writer holds it at.
    held: Option<i64>,
    to: To,
}

/// Where a kind names secrets whose versions its objects record. Another kind records none.
fn uses(kind: &str, def: &KindDef, values: &Values) -> Vec<Use> {
    let given = |name: &str| if let Some(Value::Str(s)) = value(def, values, name) { Some(s.clone()).filter(|s| !s.is_empty()) } else { None };
    match kind {
        "workload" => {
            let (subs, all) = records(def, values, "secrets");
            let one = |(i, r)| {
                let some = |name: &str| text(subs, r, name).filter(|t| !t.is_empty()).map(str::to_owned);
                Some(Use {
                    at: format!("secrets[{i}]"),
                    secret: some("secret")?,
                    field: some("field"),
                    held: if let Some(Value::Int(n)) = sub(subs, r, "version") { Some(*n) } else { None },
                    to: if some("deliver").as_deref() == Some("environment") { To::Variable(some("variable")) } else { To::File(some("path").unwrap_or_default()) },
                })
            };
            all.into_iter().enumerate().filter_map(one).collect()
        }
        "domain" => ["credential", "certificates_credential", "records_credential"]
            .iter()
            .filter_map(|at| Some(Use { at: (*at).to_owned(), secret: given(at)?, field: Some("value".into()), held: None, to: To::Here }))
            .collect(),
        registry::KIND => {
            let one = |secret| Use { at: "password".into(), secret, field: given("field"), held: None, to: To::Login };
            given("password").into_iter().map(one).collect()
        }
        _ => Vec::new(),
    }
}

/// A secret as the turn finds it.
struct Now {
    id: Id,
    /// Why the turn's writer may not have it read. Then they are told this, and nothing else of it.
    refused: Option<(&'static str, String)>,
    latest: i64,
    /// Whether each version was destroyed.
    versions: BTreeMap<i64, bool>,
}

/// The secrets of a tenant that a turn has looked at.
pub(crate) struct Book<'c, 'r> {
    c: &'c Catalog<'r>,
    vault: &'c dyn Vault,
    tenant: Id,
    writer: Id,
    kind: Id,
    /// The secret this turn changes.
    planned: Option<&'c Planned>,
    known: HashMap<String, Option<Rc<Now>>>,
}

impl<'c, 'r> Book<'c, 'r> {
    pub fn new(c: &'c Catalog<'r>, vault: &'c dyn Vault, tenant: Id, writer: Id, planned: Option<&'c Planned>) -> Result<Book<'c, 'r>, String> {
        let kind = c.kind_row(c.root, KIND)?.ok_or("there is no secret kind")?.id;
        Ok(Book { c, vault, tenant, writer, kind, planned, known: HashMap::new() })
    }

    fn now(&mut self, name: &str) -> Result<Option<Rc<Now>>, String> {
        if let Some(n) = self.known.get(name) {
            return Ok(n.clone());
        }
        let int = |n: u64| i64::try_from(n).unwrap_or(i64::MAX);
        let mut now = match self.c.find(self.tenant, self.kind, name)? {
            Some(row) => {
                let def = self.c.kind_of(&row)?.1;
                Some(Now {
                    id: row.id,
                    refused: may_read(self.c, self.tenant, name, Some(&row), self.writer)?,
                    latest: int(newest(&def, &row)),
                    versions: entries(&def, &row).iter().map(|e| (int(number(e)), destroyed(e))).collect(),
                })
            }
            None => None,
        };
        if let Some(p) = self.planned.filter(|p| p.name == name && p.fields.is_some()) {
            let n = now.get_or_insert(Now { id: self.tenant, refused: None, latest: 0, versions: BTreeMap::new() });
            n.latest = int(p.version);
            n.versions.insert(n.latest, false);
        }
        let now = now.map(Rc::new);
        self.known.insert(name.to_owned(), now.clone());
        Ok(now)
    }

    fn fields(&self, name: &str, now: &Now, version: i64) -> Option<Arc<[Field]>> {
        let version = u64::try_from(version).ok()?;
        match self.planned.filter(|p| p.name == name && p.version == version) {
            Some(p) if p.fields.is_some() => p.fields.clone(),
            Some(_) | None => self.vault.fields(now.id, version),
        }
    }
}

/// Puts in an object the versions of the secrets it reads: the one it is held at, else the one it
/// has, else the newest. Judges them if the object is given others or reads them in other ways.
pub(crate) fn record(book: &mut Book<'_, '_>, kind: &str, def: &KindDef, values: &mut Values, cur: Option<&Row>) -> Result<Vec<Refusal>, String> {
    let Some(f) = def.field(VERSIONS) else { return Ok(Vec::new()) };
    let uses = uses(kind, def, values);
    // First, and alone: what is judged below is worked out from the values, how long each is and
    // whether it is text among it.
    let mut refused = BTreeMap::new();
    for u in &uses {
        if let Some((code, why)) = book.now(&u.secret)?.and_then(|n| n.refused.clone()) {
            let field = u.at.split_once('[').map_or(&*u.at, |(field, _)| field);
            refused.entry(&u.secret).or_insert((code, field.to_owned(), why));
        }
    }
    if !refused.is_empty() {
        return Ok(refused.into_values().collect());
    }
    let before = cur.map_or(BTreeMap::new(), |row| has(def, row));
    let mut versions = BTreeMap::new();
    for u in &uses {
        let version = match u.held.or_else(|| before.get(&u.secret).copied()) {
            Some(n) => Some(n),
            None => book.now(&u.secret)?.map(|n| n.latest),
        };
        versions.extend(version.map(|n| (u.secret.clone(), n)));
    }
    let stated = values.get(&f.id).filter(|(_, dflt)| !dflt).map(|(v, _)| versions_in(v)).filter(|v| !v.is_empty());
    if stated.is_some_and(|s| s != versions) {
        return Ok(vec![(RECORDED, VERSIONS.into(), "the version of each secret an object reads is recorded, never written: hold one with the reference's own version, or leave this field out".into())]);
    }
    if !versions.is_empty() {
        values.insert(f.id, (recorded(&versions), false));
    }
    let moved = |name: &str| {
        let f = def.field(name)?;
        let new = values.get(&f.id).map_or(&Value::Absent, |(v, _)| v);
        Some(cur.is_none_or(|row| def.read(f, row.fields.get(&f.id)) != *new))
    };
    // A value that is not here stops the change that would run it, and no other change.
    let reads = versions != before || ["secrets", registry::NAMED, "password", "field", "credential", "certificates_credential", "records_credential"].iter().any(|n| moved(n) == Some(true));
    if !reads && moved("env") != Some(true) {
        return Ok(Vec::new());
    }
    judge(book, &uses, def, values, &versions, reads)
}

fn recorded(versions: &BTreeMap<String, i64>) -> Value {
    Value::Map(versions.iter().map(|(k, n)| (k.clone(), Value::Int(*n))).collect())
}

/// What a file or a copy takes of memory, whose smallest part is a page.
fn pages(bytes: usize) -> usize {
    bytes.max(1).div_ceil(PAGE) * PAGE
}

fn kib(bytes: usize) -> String {
    format!("{} KiB", bytes.div_ceil(1024))
}

/// What is wrong with what an object reads at these versions, and what it takes on a node.
fn judge(book: &mut Book<'_, '_>, uses: &[Use], def: &KindDef, values: &Values, versions: &BTreeMap<String, i64>, strict: bool) -> Result<Vec<Refusal>, String> {
    let mut out: Vec<Refusal> = Vec::new();
    let mut names: BTreeSet<String> = if let Some(Value::Map(m)) = value(def, values, "env") { m.keys().cloned().collect() } else { BTreeSet::new() };
    let mut copies: BTreeSet<&str> = BTreeSet::new();
    let mut folders: BTreeSet<&str> = BTreeSet::new();
    let login = if registry::named(def, values).is_some() { MAX_LOGIN } else { 0 };
    let (mut on_node, mut variables) = (login, 0);
    for u in uses {
        let mut bad = |code, field: &str, why: String| out.push((code, if field.is_empty() { u.at.clone() } else { format!("{}.{field}", u.at) }, why));
        let (Some(now), Some(n)) = (book.now(&u.secret)?, versions.get(&u.secret)) else { continue };
        let of = format!("version {n} of secret {}", u.secret);
        match now.versions.get(n) {
            Some(false) => {}
            Some(true) if strict => bad(NO_VERSION, "", format!("{of} was destroyed; its newest is {}", now.latest)),
            None if strict => bad(NO_VERSION, "", format!("secret {} has no version {n}; its newest is {}", u.secret, now.latest)),
            Some(true) | None => continue,
        }
        let Some(all) = book.fields(&u.secret, &now, *n) else {
            if strict && now.versions.get(n) == Some(&false) {
                bad(NO_VERSION, "", format!("the value of {of} is not here (R0501): set the secret again"));
            }
            continue;
        };
        let read: Vec<&Field> = all.iter().filter(|f| u.field.as_ref().is_none_or(|n| *n == f.name)).collect();
        if let (Some(field), true) = (&u.field, read.is_empty()) {
            let has: Vec<&str> = all.iter().map(|f| f.name.as_str()).collect();
            bad(NO_FIELD, "", format!("{of} has no field {field}; it has {}", has.join(", ")));
        }
        match u.to {
            To::File(_) | To::Variable(_) if copies.insert(&u.secret) => on_node += copy(&all),
            To::Login if copy(&all) > MAX_LOGIN => {
                bad(START, "", format!("{of} takes {} on a node, and the login of a registry at most {}: keep it in a secret of its own", kib(copy(&all)), kib(MAX_LOGIN)));
            }
            To::File(_) | To::Variable(_) | To::Here | To::Login => {}
        }
        if let To::File(path) = &u.to {
            // Every folder of the path is made in the node's memory too, one for all that are in it.
            let above = path.match_indices('/').map(|(n, _)| &path[..n]).filter(|f| f.len() > "/run".len());
            folders.extend(above.chain(u.field.is_none().then_some(path.as_str())));
        }
        for f in read {
            match &u.to {
                To::File(_) => on_node += pages(f.bytes),
                To::Here => {}
                To::Login if f.bytes == 0 || f.variable.is_none() => bad(codes::RANGE, "", format!("field {} of {of} is no password: it is empty, or no text", f.name)),
                To::Login => {}
                To::Variable(named) => {
                    let name = named.as_ref().unwrap_or(&f.name);
                    // One that names its field was judged with the workload, but for a clash.
                    if let Some(why) = variable_fault(name).filter(|_| u.field.is_none()) {
                        bad(codes::RANGE, "", format!("{of} becomes a variable for each field: {why}"));
                    } else if !names.insert(name.clone()) {
                        bad(codes::RANGE, "", format!("variable {name} is set twice: by {of}, and in env or by another secret"));
                    }
                    let Some(long) = f.variable else {
                        bad(codes::RANGE, "", format!("field {} of {of} is not text without a zero byte, which is all a variable holds: deliver it as a file", f.name));
                        continue;
                    };
                    let takes = name.len() + 1 + long;
                    variables += takes;
                    on_node += 3 * takes;
                }
            }
        }
    }
    on_node += pages(0) * folders.len();
    if variables > MAX_VARIABLES {
        out.push((START, "secrets".into(), format!("the variables from its secrets take {}; a workload's take at most {}: deliver them as files", kib(variables), kib(MAX_VARIABLES))));
    }
    if on_node > MAX_ON_NODE {
        let login = if login > 0 { format!(", and the login of a registry {}", kib(login)) } else { String::new() };
        let msg = format!("its secrets take {} of a node's memory, and an instance's take at most {}: a file takes whole pages of 4 KiB, a folder one, a variable three times its length, each version twice its own{login}", kib(on_node), kib(MAX_ON_NODE));
        out.push((START, "secrets".into(), msg));
    }
    Ok(out)
}

/// What a node's own copy of a version takes: hex, with each field's name.
fn copy(fields: &[Field]) -> usize {
    pages(fields.iter().map(|f| 2 * f.bytes + f.name.len() + 32).sum())
}

/// Refuses an object that refers to a secret another writer wrote, or to the control plane's own:
/// it would be given the value. The second is refused whether the secret is there yet or not.
pub(crate) fn may_read(c: &Catalog<'_>, tenant: Id, name: &str, secret: Option<&Row>, writer: Id) -> Result<Option<(&'static str, String)>, String> {
    if let Some(by) = own_secret(name).filter(|_| tenant == c.root) {
        return Ok(Some((OWN, format!("secret {name} is the control plane's own, of its controller {by}: no object names it"))));
    }
    let Some(secret) = secret else { return Ok(None) };
    if secret.writer == writer {
        return Ok(None);
    }
    let by = c.get(secret.writer)?.map(|w| w.name).unwrap_or_default();
    Ok(Some((THEIRS, format!("secret {name} was written by {by}, and an object reads only a secret its own writer wrote: whoever writes this sets a secret of their own"))))
}

/// An object that a change of a secret moves to another version of it.
pub(crate) struct Moved {
    pub kind: String,
    pub row: RowOp,
    /// As a plan shows it.
    pub shown: Json,
}

/// The objects that move with a change of a secret: all that read it and are not held at a version.
pub(crate) fn follow(book: &mut Book<'_, '_>, planned: &Planned, writer: Id, held: &mut usize, rejections: &mut Vec<Rejection>) -> Result<Vec<Moved>, String> {
    let mut out: Vec<Moved> = Vec::new();
    if !planned.moves || !rejections.is_empty() {
        return Ok(out);
    }
    let c = book.c;
    let to = i64::try_from(planned.version).map_err(|_| "a version's number")?;
    let mut named = 0;
    let mut too_many = None;
    let mut refused = Vec::new();
    each_reader(c, book.tenant, book.kind, &planned.name, planned.cur, |cur| {
        if cur.state != State::Live || cur.class != Class::Declared {
            return Ok(true);
        }
        let (krow, def) = c.kind_of(&cur)?;
        let Some(f) = def.field(VERSIONS).filter(|_| krow.tenant == c.root) else { return Ok(true) };
        let values: Values = Catalog::values(&def, &cur).into_iter().map(|(id, _, v)| (id, (v, false))).collect();
        let uses = uses(&krow.name, &def, &values);
        let old = has(&def, &cur);
        if uses.iter().any(|u| u.secret == planned.name && u.held.is_some()) || old.get(&planned.name) == Some(&to) {
            return Ok(true);
        }
        let mut reject = |code, field: Option<String>, message| refused.push(Rejection { code, object: cur.name.clone(), kind: krow.name.clone(), field, message });
        if cur.writer != writer {
            let by = c.get(cur.writer)?.map(|w| w.name).unwrap_or_default();
            reject(WRITER, None, format!("it would move to version {to} of secret {}, and its writer is {by}", planned.name));
            return Ok(true);
        }
        let mut new = old.clone();
        new.insert(planned.name.clone(), to);
        for (code, field, message) in judge(book, &uses, &def, &values, &new, true)? {
            reject(code, Some(field), message);
        }
        let mut written = Written::of(&cur.fields);
        written.defaulted.remove(&f.id);
        if cur.kind_rev != krow.rev {
            written.shape.get_or_insert(cur.kind_rev);
        }
        let mut set = Fields::from([(f.id, encode(&recorded(&new)))]);
        let mut olds = Fields::from([(f.id, encode(&recorded(&old)))]);
        shapes::set_record(&written, &cur.fields, &mut set, &mut olds);
        *held += ROW + set.values().chain(olds.values()).map(|v| v.0.len()).sum::<usize>();
        named += uses.len();
        let shown = json!({"id": f.id.0, "name": f.name, "old": display(&f.ty, &recorded(&old)), "new": display(&f.ty, &recorded(&new))});
        out.push(Moved {
            kind: krow.name.clone(),
            shown: json!({"op": "update", "kind": krow.name, "name": cur.name, "id": ng_authz::id_text(cur.id), "fields": [shown]}),
            row: RowOp {
                op: Op::Update,
                id: cur.id,
                tenant: cur.tenant,
                kind: krow.id,
                kind_rev: krow.rev,
                class: cur.class,
                name: cur.name.clone(),
                rev: cur.rev + 1,
                prev: cur.rev,
                writer: cur.writer,
                target: cur.target,
                set,
                old: olds,
            },
        });
        // One changeset writes no more than another may, the secret itself among it.
        too_many = if out.len() >= MAX_CHANGES {
            Some((COUNT, format!("more than {} objects would move", MAX_CHANGES - 1)))
        } else if named > MAX_REFS {
            Some((COUNT, format!("the objects that would move name secrets {named} times, over the limit of {MAX_REFS}")))
        } else if *held > MAX_HELD {
            Some((SIZE, format!("the objects that would move come to more than {MAX_HELD} bytes")))
        } else {
            None
        };
        Ok(too_many.is_none() && refused.len() < MAX_CHANGES)
    })?;
    rejections.append(&mut refused);
    if let Some((code, why)) = too_many {
        let msg = format!("{why} in one changeset: make the version with `stage`, and name it in each object, in parts");
        rejections.push(Rejection { code, object: planned.name.clone(), kind: KIND.into(), field: None, message: msg });
    }
    Ok(out)
}

/// A secret's versions as a plan shows a change of them: those that differ, and not the hundreds
/// that do not.
pub(crate) fn differing(old: &Json, new: &Json) -> (Json, Json) {
    let (Json::Array(o), Json::Array(n)) = (old, new) else { return (old.clone(), new.clone()) };
    let only = |a: &[Json], b: &[Json]| Json::Array(a.iter().filter(|x| !b.contains(x)).cloned().collect());
    (only(o, n), only(n, o))
}

/// Removes the values of versions the store has recorded as destroyed, and of secrets it has
/// recorded as deleted, which a kill in between left. One the store knows nothing of stays: the
/// store may be a copy that is older than the values.
pub(crate) fn sweep(c: &Catalog<'_>, vault: &dyn Vault) -> Result<(), String> {
    let mut secrets: BTreeMap<Id, Vec<u64>> = BTreeMap::new();
    for (id, n) in vault.versions() {
        secrets.entry(id).or_default().push(n);
    }
    for (id, held) in secrets {
        let Some(row) = c.get(id)? else { continue };
        if row.state == State::Retired {
            vault.remove(id, None)?;
            continue;
        }
        let def = c.kind_of(&row)?.1;
        for e in entries(&def, &row).iter().filter(|e| held.contains(&number(e))) {
            if destroyed(e) {
                vault.remove(id, Some(number(e)))?;
            } else {
                vault.recorded(id, number(e));
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_time_is_read_as_it_was() {
        for (ms, text) in [
            (0, "1970-01-01T00:00:00Z"),
            (951_782_399_999, "2000-02-28T23:59:59Z"),
            (951_868_800_000, "2000-03-01T00:00:00Z"),
            (1_709_164_800_000, "2024-02-29T00:00:00Z"),
            (1_798_761_599_000, "2026-12-31T23:59:59Z"),
            (4_107_542_400_000, "2100-03-01T00:00:00Z"),
        ] {
            assert_eq!(time(ms), text);
            assert_eq!(time_ms(text), Some(ms.div_euclid(1000) * 1000));
        }
        for text in ["", "2026-12-23", "2026-02-30T00:00:00Z", "2026-12-23T04:05:06+01:00", "2026-12-23T04:05:06Zé"] {
            assert_eq!(time_ms(text), None, "{text}");
        }
    }

    #[test]
    fn a_text_is_as_long_as_runsc_writes_it() {
        let of = |v: &[u8]| Field::of("f", v).variable;
        assert_eq!(of("a\"\\\n<\u{1}é\u{2028}".as_bytes()), Some(1 + 2 + 2 + 2 + 6 + 6 + 2 + 6));
        assert_eq!((of(b""), of(b"a\0"), of(b"\xff")), (Some(0), None, None));
    }
}
