//! A declaration as the runtime follows it: forward, from a changed row to the objects to ask
//! about, and back, from an object to the rows its view holds. Both walk the same paths, so what a
//! view holds and what asks again are one statement.

use crate::Look;
use ng_kinds::{ANY_KIND, Declaration, KindDef, OWN_SECRETS, Observation, PathStep, ReadField, Runs, ref_paths};
use ng_model::{Change, Class, FieldId, Id, Index, Op, Row, State};
use std::cell::RefCell;
use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

/// A controller's declaration at one revision.
pub(crate) struct Declared {
    pub rev: u64,
    pub of: Declaration,
    pub reads: Vec<Read>,
}

/// All that a declaration reads of one kind by one path.
pub(crate) struct Read {
    pub kind: String,
    pub path: Vec<PathStep>,
    /// That a row is there, and its state.
    state: bool,
    any: bool,
    fields: BTreeSet<String>,
}

/// A row that changed, with all that changed of it since the runtime last looked.
pub(crate) struct Changed {
    pub row: Row,
    /// None: the kind is a tenant's own.
    pub kind: Option<String>,
    /// It was made, retired or ended.
    pub state: bool,
    pub retired: bool,
    pub fields: BTreeSet<String>,
    /// The entries that may have taken a reference out of it.
    pub parted: Vec<Index>,
}

impl Declared {
    pub fn new(rev: u64, of: Declaration) -> Declared {
        let mut reads: Vec<Read> = Vec::new();
        for r in &of.reads {
            let at = reads.iter().position(|x| x.kind == r.kind && x.path == r.path).unwrap_or_else(|| {
                reads.push(Read { kind: r.kind.clone(), path: r.path.clone(), state: false, any: false, fields: BTreeSet::new() });
                reads.len() - 1
            });
            match &r.field {
                ReadField::State => reads[at].state = true,
                ReadField::Any => reads[at].any = true,
                ReadField::Named(name) => {
                    reads[at].fields.insert(name.clone());
                }
            }
        }
        Declared { rev, of, reads }
    }

    /// Why the runtime cannot follow it, when it cannot: a controller that would never be asked is
    /// refused, and not taken in silence.
    pub fn followed(&self) -> Result<(), String> {
        let name = &self.of.name;
        if self.of.runs != Runs::Runtime {
            return Err(format!("the store declares that the runtime does not run the controller {name}"));
        }
        for r in &self.reads {
            let whole = |step: &PathStep| matches!(step, PathStep::Targets | PathStep::All | PathStep::Placed | PathStep::Function(_));
            let other = |step: &PathStep| matches!(step, PathStep::Function(name) if name != OWN_SECRETS);
            if r.path.iter().any(other) || r.path.len() > 1 && r.path.iter().any(whole) {
                return Err(format!("the controller {name} reads {} by the path {:?}, which this release does not follow", r.kind, r.path));
            }
        }
        Ok(())
    }

    /// Whether it is told what nodes say of instances.
    pub fn observes_instances(&self) -> bool {
        let of_an_instance = |o: &Observation| matches!(o, Observation::InstanceReadiness | Observation::InstanceState | Observation::InstanceExecution);
        self.of.observes.iter().any(of_an_instance)
    }

    pub fn observes_volumes(&self) -> bool {
        self.of.observes.contains(&Observation::VolumeState)
    }

    /// What nodes say of runs of backups.
    pub fn observes_backups(&self) -> bool {
        self.of.observes.contains(&Observation::VolumeBackup)
    }

    /// That a person asks for a backup of a volume now.
    pub fn observes_asks(&self) -> bool {
        self.of.observes.contains(&Observation::VolumeAsked)
    }

    pub fn observes_nodes(&self) -> bool {
        self.of.observes.contains(&Observation::NodeSession)
    }

    /// What nodes say of their gateways.
    pub fn observes_gateways(&self) -> bool {
        self.of.observes.contains(&Observation::GatewayState)
    }

    pub fn observes_signed_out(&self) -> bool {
        self.of.observes.contains(&Observation::GatewaySignedOut)
    }

    /// How long after a check of an outside system the next is due, in milliseconds. None: it declares
    /// none of it.
    pub fn period(&self, system: &str) -> Option<i64> {
        self.of.checks.iter().find(|c| c.system == system).map(|c| i64::try_from(c.period_ms).unwrap_or(i64::MAX))
    }
}

impl Read {
    /// Whether every row of the kind concerns every object.
    pub fn is_of_all(&self) -> bool {
        self.path == [PathStep::All]
    }

    /// Whether a view holds every row of the kind, though each concerns only what is on its node.
    pub fn is_of_placed(&self) -> bool {
        self.path == [PathStep::Placed]
    }

    pub fn is_of_itself(&self) -> bool {
        self.path == [PathStep::Itself]
    }

    pub fn is_of_targets(&self) -> bool {
        self.path == [PathStep::Targets]
    }

    /// Whether it is of the controller's own secrets, each of which concerns every object.
    pub fn is_of_own_secrets(&self) -> bool {
        matches!(&self.path[..], [PathStep::Function(name)] if name == OWN_SECRETS)
    }

    /// Whether it is of a row's kind, which has no name when it is a tenant's own.
    pub fn is_of(&self, kind: Option<&str>, class: Class) -> bool {
        self.kind == ANY_KIND && class == Class::Declared || kind == Some(self.kind.as_str())
    }

    pub fn shows(&self, field: &str) -> bool {
        self.any || self.fields.contains(field)
    }

    /// Whether anything it reads is in a change.
    pub fn sees(&self, c: &Changed) -> bool {
        c.state || c.fields.iter().any(|f| self.shows(f)) || self.state && self.is_of_targets() && !c.parted.is_empty()
    }
}

impl Changed {
    /// The rows that a part of the store's changes names, each once, as they are now.
    pub fn of(look: &Look<'_>, changes: &[Change]) -> Result<Vec<Changed>, String> {
        let mut by_row: BTreeMap<Id, Vec<&Change>> = BTreeMap::new();
        for c in changes {
            by_row.entry(c.id).or_default().push(c);
        }
        let mut out = Vec::new();
        for (id, changes) in by_row {
            let row = look.get(id)?.ok_or("a row that changed is not there")?;
            let (_, def) = look.kind_of(&row)?;
            let parts = |c: &Change| match c.op {
                Op::Insert => false,
                Op::Retire | Op::Tombstone => true,
                Op::Update => c.fields.iter().any(|f| refers(&def, *f)),
            };
            let named = |f: &FieldId| def.by_id(*f).map(|f| f.name.clone());
            out.push(Changed {
                kind: look.kind_named(row.kind)?,
                state: changes.iter().any(|c| c.op != Op::Update),
                retired: row.state == State::Retired,
                fields: changes.iter().flat_map(|c| &c.fields).filter_map(named).collect(),
                parted: changes.iter().filter(|c| parts(c)).map(|c| c.index).collect(),
                row,
            });
        }
        Ok(out)
    }
}

/// Whether a field holds references.
fn refers(def: &KindDef, field: FieldId) -> bool {
    let mut paths = Vec::new();
    if let Some(f) = def.by_id(field) {
        ref_paths(&f.ty, "", &mut paths);
    }
    !paths.is_empty()
}

/// The objects that a changed row leads to by a read's path, of whatever kind. `was` is what it
/// referred to before the change, for a path that follows that.
pub(crate) fn lead(look: &Look<'_>, read: &Read, c: &Changed, was: &BTreeSet<Id>) -> Result<BTreeSet<Id>, String> {
    if !read.sees(c) {
        return Ok(BTreeSet::new());
    }
    if read.is_of_targets() {
        let now: BTreeSet<Id> = look.refers_to(c.row.id, None)?.into_iter().collect();
        // Of a row's state, what counts is what it stopped referring to, and at its end all of it.
        let reads_a_field = read.any || !read.fields.is_empty();
        let all = c.row.state != State::Live || reads_a_field;
        return Ok(if all { &now | was } else { was - &now });
    }
    walk(look, read, &c.row)
}

/// The objects a row leads to now.
pub(crate) fn walk(look: &Look<'_>, read: &Read, row: &Row) -> Result<BTreeSet<Id>, String> {
    let mut at = BTreeSet::from([row.id]);
    for step in &read.path {
        let mut next = BTreeSet::new();
        for id in at {
            match step {
                PathStep::Itself => {
                    next.insert(id);
                }
                // A decision is about the object that such a field names. Only the first step is of
                // this sort, so the row is the changed one.
                PathStep::Field(name) => match row.target {
                    Some(target) => {
                        next.insert(target);
                    }
                    None => next.extend(look.refers_to(id, Some(name))?),
                },
                PathStep::Referrers { kind, field } => next.extend(look.referrers(id, kind, Some(field))?.iter().map(|r| r.id)),
                PathStep::Placed => {
                    let Some(node) = node_of(look, row)? else { continue };
                    for kind in ON_NODES {
                        next.extend(look.referrers(node, kind, Some("node"))?.iter().filter_map(|r| r.target));
                    }
                }
                PathStep::Targets | PathStep::All | PathStep::Function(_) => {}
            }
        }
        at = next;
    }
    Ok(at)
}

/// The kinds whose rows put an object on a node.
const ON_NODES: [&str; 2] = ["instance", "volume_node"];

/// The node a row is, or is about. A row that ended refers to nothing: what is said of a node ends
/// with the node itself, whose own row leads to all that was on it.
pub(crate) fn node_of(look: &Look<'_>, row: &Row) -> Result<Option<Id>, String> {
    if look.kind_named(row.kind)?.as_deref() == Some("node") {
        return Ok(Some(row.id));
    }
    look.node_of(row.id)
}

/// The rows a view holds of what is read by paths from its object.
pub(crate) struct Back<'l, 'a> {
    look: &'l Look<'a>,
    controller: &'l str,
    /// The decisions about an object, which several paths go by.
    about: RefCell<BTreeMap<Id, Arc<Vec<Row>>>>,
}

impl<'l, 'a> Back<'l, 'a> {
    pub fn new(look: &'l Look<'a>, controller: &'l str) -> Back<'l, 'a> {
        Back { look, controller, about: RefCell::default() }
    }

    fn about(&self, id: Id) -> Result<Arc<Vec<Row>>, String> {
        if let Some(rows) = self.about.borrow().get(&id) {
            return Ok(Arc::clone(rows));
        }
        let rows = Arc::new(self.look.about(id)?);
        self.about.borrow_mut().insert(id, Arc::clone(&rows));
        Ok(rows)
    }

    /// The rows of the read's kind that lead to an object. The object itself is among them only where
    /// the path is all of the kind.
    pub fn rows(&self, read: &Read, object: Id) -> Result<Vec<Row>, String> {
        let look = self.look;
        let Some((krow, _)) = look.kind(&read.kind)? else { return Ok(Vec::new()) };
        let mut at = BTreeSet::from([object]);
        let mut rows: BTreeMap<Id, Row> = BTreeMap::new();
        for step in read.path.iter().rev() {
            let mut next = BTreeSet::new();
            for id in at {
                match step {
                    PathStep::Itself => {}
                    PathStep::Referrers { field, .. } => next.extend(look.refers_to(id, Some(field))?),
                    PathStep::Field(_) if look.is_decision(&read.kind)? => rows.extend(self.about(id)?.iter().filter(|r| r.kind == krow.id).map(|r| (r.id, r.clone()))),
                    PathStep::Field(name) => rows.extend(look.referrers(id, &read.kind, Some(name))?.into_iter().map(|r| (r.id, r))),
                    PathStep::Targets => rows.extend(look.referrers(id, &read.kind, None)?.into_iter().map(|r| (r.id, r))),
                    PathStep::All | PathStep::Placed => rows.extend(look.everywhere(&read.kind)?.into_iter().map(|r| (r.id, r))),
                    // There is one function.
                    PathStep::Function(_) => rows.extend(look.own_secrets(self.controller)?.into_iter().map(|r| (r.id, r))),
                }
            }
            at = next;
        }
        // Where the path begins with referrers, the rows are what the last step came to.
        for id in at {
            rows.extend(look.get(id)?.filter(|r| r.kind == krow.id && r.state != State::Retired).map(|r| (id, r)));
        }
        if !read.is_of_all() && !read.is_of_placed() {
            rows.remove(&object);
        }
        Ok(rows.into_values().collect())
    }
}
