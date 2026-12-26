//! A controller's declaration (ADR 0030): what it acts on, reads, observes, writes and waits for,
//! as an object of the kind `controller` in the root tenant, written by the release alone. This is
//! its only form: the seed states it, the store holds it, admission refuses a decision row of a
//! kind it does not write, and the runtime reads for a controller what it names and nothing else.
//! A set of declarations is checked against the kinds before it is written.

use crate::kind::KindDef;
use crate::types::{display, ref_paths};
use crate::{Class, codes};
use ng_model::Fields;
use serde::{Deserialize, Deserializer, de::Error};
use serde_json::{Map, Value as Json};
use std::collections::BTreeSet;

/// The kind a declaration is an object of.
pub const CONTROLLER: &str = "controller";
/// The kind of a node, and the field by which a row names one.
const NODE: &str = "node";
/// The one controller that ends objects of a declared kind, and the kind (ADR 0004). A person's
/// sign-in is written when it is admitted, and ends for its time or because a gateway was told so.
/// The controller makes and changes none.
pub const ENDS: (&str, &str) = ("sign-in", "sign_in");
/// In `acts_on` or a read's kind: every declared kind, a tenant's included.
pub const ANY_KIND: &str = "*";
/// The one function of the release that a read's path may name: the root's secrets whose names are
/// kept for the controller (ADR 0029).
pub const OWN_SECRETS: &str = "own-secrets";
/// The release's named durations a due time may add.
const DURATIONS: &[&str] = &["reset_after", "progress_deadline", "settle", "child_oom", "refill", "silent_after", "run_deadline"];

/// One controller's declaration.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Declaration {
    #[serde(default)]
    pub name: String,
    pub runs: Runs,
    /// The kinds it is invoked for, or `ANY_KIND`.
    pub acts_on: Vec<String>,
    pub reads: Vec<FieldRead>,
    pub observes: Vec<Observation>,
    /// The decision kinds it writes, and for one controller a kind it ends. Admission refuses it any
    /// other.
    pub writes: Vec<String>,
    pub due: Vec<Due>,
    pub checks: Vec<Check>,
    /// The codes of the diagnoses it opens.
    pub diagnoses: Vec<String>,
    /// How many decisions about one object it has in hand.
    pub budget: u32,
    /// The running time after which it has one more.
    pub refill_ms: u64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Runs {
    /// Invoked by what it declares.
    Runtime,
    /// Called by a node's session.
    Session,
}

/// One field a controller reads, and how a changed row leads to the object it acts on.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct FieldRead {
    pub kind: String,
    pub field: ReadField,
    #[serde(deserialize_with = "path")]
    pub path: Vec<PathStep>,
    /// Only rows it wrote itself: such a read orders nothing.
    #[serde(deserialize_with = "yes")]
    pub own: bool,
}

/// What of a row is read.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ReadField {
    /// That the row is there, and its state.
    State,
    Any,
    Named(String),
}

/// One step of a path, walked from the changed row.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PathStep {
    /// The row is the object.
    Itself,
    /// The row's field names the object.
    Field(String),
    /// Every object of a kind whose field refers to the object reached so far.
    Referrers { kind: String, field: String },
    /// Every object the row refers to, now or just before the change.
    Targets,
    /// A named function of the release. There is one, [`OWN_SECRETS`].
    Function(String),
    /// Every object the controller acts on.
    All,
    /// Of a node, or of a row about one: the objects with a decision on that node. One that has
    /// none there waits for the node or for room, and a change of either ends its wait.
    Placed,
}

/// What nodes report that a controller is invoked by. It is held in memory and never stored.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
pub enum Observation {
    #[serde(rename = "instance.readiness")]
    InstanceReadiness,
    #[serde(rename = "instance.state")]
    InstanceState,
    #[serde(rename = "instance.execution")]
    InstanceExecution,
    #[serde(rename = "volume.state")]
    VolumeState,
    /// What a node says of a run of backups.
    #[serde(rename = "volume.backup")]
    VolumeBackup,
    /// That a person asks for a backup now.
    #[serde(rename = "volume.asked")]
    VolumeAsked,
    #[serde(rename = "node.session")]
    NodeSession,
    /// That a gateway serves, or why it does not.
    #[serde(rename = "gateway.state")]
    GatewayState,
    /// The sign-ins that ended at a gateway.
    #[serde(rename = "gateway.signed_out")]
    GatewaySignedOut,
}

/// A time a controller waits for.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Due {
    pub kind: String,
    pub field: ReadField,
    pub form: DueForm,
    pub clock: Clock,
    /// The release's named duration added to the form's time; empty for none.
    pub duration: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DueForm {
    /// A field that holds the time.
    Field,
    /// The entry that started the wait, and a duration.
    Entry,
    /// The record's last entry, and whole periods.
    Period,
    /// A report, and a duration: kept in memory with the report.
    Report,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Clock {
    /// Counts while the control plane runs: its own waits.
    Running,
    /// Dates the outside world sets.
    Wall,
}

/// An outside system a controller checks, and how often.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Check {
    pub system: String,
    pub period_ms: u64,
}

impl<'de> Deserialize<'de> for ReadField {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<ReadField, D::Error> {
        let s = String::deserialize(d)?;
        Ok(match s.as_str() {
            "" => ReadField::State,
            "*" => ReadField::Any,
            _ => ReadField::Named(s),
        })
    }
}

fn yes<'de, D: Deserializer<'de>>(d: D) -> Result<bool, D::Error> {
    Ok(String::deserialize(d)? == "yes")
}

/// A path as stored: steps joined by `/`.
fn path<'de, D: Deserializer<'de>>(d: D) -> Result<Vec<PathStep>, D::Error> {
    let s = String::deserialize(d)?;
    let step = |step: &str| {
        let (op, arg) = step.split_once(':').unwrap_or((step, ""));
        Some(match (op, arg.is_empty()) {
            ("self", true) => PathStep::Itself,
            ("targets", true) => PathStep::Targets,
            ("all", true) => PathStep::All,
            ("placed", true) => PathStep::Placed,
            ("field", false) => PathStep::Field(arg.into()),
            ("fn", false) => PathStep::Function(arg.into()),
            ("referrers", false) => arg.split_once('.').map(|(k, f)| PathStep::Referrers { kind: k.into(), field: f.into() })?,
            _ => return None,
        })
    };
    s.split('/').map(step).collect::<Option<Vec<_>>>().ok_or_else(|| D::Error::custom(format!("the path {s:?} has a step there is none of")))
}

impl Declaration {
    /// The declaration a `controller` object holds, by its kind's definition.
    pub fn of(name: &str, def: &KindDef, stored: &Fields) -> Result<Declaration, String> {
        let shown: Map<String, Json> = def.fields.iter().map(|f| (f.name.clone(), display(&f.ty, &def.read(f, stored.get(&f.id))))).collect();
        let d = Declaration::deserialize(Json::Object(shown)).map_err(|e| format!("{}: controller {name}: {e}", codes::DECL_UNKNOWN))?;
        Ok(Declaration { name: name.to_owned(), ..d })
    }

    /// Whether it acts on objects of a kind.
    pub fn acts_on_kind(&self, name: &str, class: Class) -> bool {
        self.acts_on.iter().any(|a| a == name || a == ANY_KIND && class == Class::Declared)
    }
}

/// Checks a set of declarations: every kind, field, path and diagnosis one names exists (P0802),
/// and the order their reads and writes give has no cycle (P0801).
pub(crate) fn check_declarations(ds: &[Declaration], kind: &dyn Fn(&str) -> Option<KindDef>) -> Result<(), Vec<String>> {
    let mut out = Vec::new();
    let has = |def: Option<&KindDef>, f: &ReadField| match f {
        ReadField::State | ReadField::Any => true,
        ReadField::Named(n) => def.is_some_and(|d| d.field(n).is_some()),
    };
    for d in ds {
        let mut bad = |msg: String| out.push(format!("{}: controller {}: {msg}", codes::DECL_UNKNOWN, d.name));
        for a in d.acts_on.iter().filter(|a| *a != ANY_KIND) {
            if kind(a).is_none_or(|k| k.class != Class::Declared) {
                bad(format!("it acts on {a:?}, which is not a declared kind"));
            }
        }
        for w in &d.writes {
            if kind(w).is_none_or(|k| k.class != Class::Decision && (d.name.as_str(), w.as_str()) != ENDS) {
                bad(format!("it writes {w:?}, which is not a decision kind"));
            }
        }
        for r in &d.reads {
            let def = kind(&r.kind);
            if r.kind != ANY_KIND && def.is_none() || !has(def.as_ref(), &r.field) {
                bad(format!("it reads {}, {:?}, which does not exist", r.kind, r.field));
                continue;
            }
            if r.own && !d.writes.contains(&r.kind) {
                bad(format!("it reads rows of its own of {}, which it does not write", r.kind));
            }
            for (i, step) in r.path.iter().enumerate() {
                let good = match step {
                    PathStep::Itself => i == 0 && (r.kind == ANY_KIND || def.as_ref().is_some_and(|k| d.acts_on_kind(&r.kind, k.class))),
                    PathStep::Field(f) => i == 0 && def.as_ref().is_some_and(|k| k.field(f).is_some()),
                    PathStep::Referrers { kind: k, field } => {
                        let mut refs = Vec::new();
                        if let Some(k) = kind(k)
                            && let Some(f) = k.field(field)
                        {
                            ref_paths(&f.ty, "", &mut refs);
                        }
                        !refs.is_empty()
                    }
                    PathStep::Function(f) => f == OWN_SECRETS && r.path.len() == 1 && r.kind == "secret",
                    PathStep::Placed => r.path.len() == 1 && def.as_ref().is_some_and(|k| r.kind == NODE || k.field(NODE).is_some()),
                    PathStep::Targets | PathStep::All => true,
                };
                if !good {
                    bad(format!("its read of {}, {:?}, has a path that leads nowhere at {step:?}", r.kind, r.field));
                }
            }
        }
        for u in &d.due {
            let def = kind(&u.kind);
            if def.is_none() || !has(def.as_ref(), &u.field) {
                bad(format!("it waits on {}, {:?}, which does not exist", u.kind, u.field));
            }
            if !u.duration.is_empty() && !DURATIONS.contains(&u.duration.as_str()) {
                bad(format!("the release has no duration {:?}", u.duration));
            }
        }
        for code in &d.diagnoses {
            if !d.acts_on.iter().filter_map(|a| kind(a)).any(|k| k.diagnoses.iter().any(|x| x["code"] == **code)) {
                bad(format!("no kind it acts on declares the diagnosis {code}"));
            }
        }
    }
    if let Err(left) = order(ds) {
        out.push(format!("{}: the declarations of {} form a cycle, so no order can be derived", codes::DECL_CYCLE, left.join(", ")));
    }
    if out.is_empty() { Ok(()) } else { Err(out) }
}

/// The controllers' names in the order they are asked about one object: one that writes a kind
/// before one that reads it. A controller's own rows order nothing. Err: the names of those that
/// have no order.
pub fn order(ds: &[Declaration]) -> Result<Vec<&str>, Vec<&str>> {
    let before = |w: &Declaration, r: &Declaration| w.name != r.name && r.reads.iter().any(|x| !x.own && w.writes.contains(&x.kind));
    let mut left: BTreeSet<&str> = ds.iter().map(|d| d.name.as_str()).collect();
    let mut out = Vec::new();
    while let Some(next) = ds.iter().find(|r| left.contains(r.name.as_str()) && !ds.iter().any(|w| left.contains(w.name.as_str()) && before(w, r))) {
        left.remove(next.name.as_str());
        out.push(next.name.as_str());
    }
    if left.is_empty() { Ok(out) } else { Err(left.into_iter().collect()) }
}
