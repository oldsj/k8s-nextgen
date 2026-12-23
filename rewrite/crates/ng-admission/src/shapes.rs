//! What a put gives each field, and what the object records of it (ADR 0002): the fields nobody
//! set, and the kind revision whose shape the input was written in.
//!
//! Input that does not fit the kind's current shape is tried against the shapes the kind accepts,
//! newest first, and carried forward by the migration steps stored on the kind's revisions. A
//! shape ends at a revision that has steps: the shapes back are counted by those.

use crate::eval::Values;
use ng_authz::Catalog;
use ng_kinds::{FieldBad, KindDef, Value, WRITTEN, Written, decode, describe_steps, encode, forward, stated};
use ng_model::{FieldId, Fields, Page, Raw, Row};
use serde_json::{Map, Value as Json};
use std::collections::BTreeMap;
use std::rc::Rc;

/// A revision of a kind that ended a shape: the definitions before it and at it.
struct End {
    rev: u64,
    before: Rc<KindDef>,
    at: Rc<KindDef>,
}

/// The ends of a kind's older shapes, newest first.
pub(crate) struct Shapes(Vec<End>);

impl Shapes {
    pub fn of(c: &Catalog<'_>, krow: &Row) -> Result<Shapes, String> {
        let mut revs: Vec<Row> = Vec::new();
        let mut after = None;
        loop {
            let p = c.reader().history(krow.id, Page { after: after.take(), limit: 0 }).map_err(|e| format!("the store's read failed: {e:?}"))?;
            revs.extend(p.items);
            match p.next {
                Some(n) => after = Some(n),
                None => break,
            }
        }
        let mut out = Vec::new();
        for w in revs.windows(2) {
            let at = c.def(&w[0])?;
            if !at.migration.is_empty() {
                out.push(End { rev: w[0].rev, before: c.def(&w[1])?, at });
            }
        }
        Ok(Shapes(out))
    }

    /// How many shapes back a kind revision is: 0 for the current shape.
    pub fn back(&self, rev: u64) -> usize {
        self.0.iter().take_while(|e| e.rev > rev).count()
    }
}

/// An input as read: the values it states, and, when it was in an older shape, the last kind
/// revision of that shape and the steps it was carried by, in words.
pub(crate) struct Input {
    pub stated: BTreeMap<FieldId, Value>,
    pub older: Option<(u64, String)>,
}

/// Reads an input against the kind's current shape or, when it does not fit and `older` allows
/// it, the newest older shape it fits whole. The refusals are the current shape's.
pub(crate) fn read(kind: &str, def: &KindDef, authored: &Map<String, Json>, older: bool, shapes: impl FnOnce() -> Result<Rc<Shapes>, String>) -> Result<Result<Input, Vec<FieldBad>>, String> {
    let bad = match stated(kind, def, authored) {
        Ok(stated) => return Ok(Ok(Input { stated, older: None })),
        Err(bad) => bad,
    };
    if !older || def.accepts == 0 {
        return Ok(Err(bad));
    }
    let ends = &shapes()?.0;
    for n in 0..ends.len().min(def.accepts as usize) {
        let changes: Vec<(&KindDef, &KindDef)> = ends[..=n].iter().rev().map(|e| (&*e.before, &*e.at)).collect();
        let Some(now) = forward(kind, &ends[n].before, &changes, def, authored) else { continue };
        if let Ok(stated) = stated(kind, def, &now) {
            let steps: Vec<String> = changes.iter().map(|(_, at)| describe_steps(&at.migration)).collect();
            return Ok(Ok(Input { stated, older: Some((ends[n].rev - 1, steps.join(", "))) }));
        }
    }
    Ok(Err(bad))
}

/// A put's value of every field, and whether each is a default nobody chose. A field left out of
/// a new object takes the default. One left out of an object that is there keeps the value it has
/// if that was a default, whatever the default is today, and takes today's if somebody had set
/// it.
pub(crate) fn fill(def: &KindDef, cur: Option<&Row>, mut stated: BTreeMap<FieldId, Value>) -> Values {
    let written = cur.map(|r| Written::of(&r.fields)).unwrap_or_default();
    let value = |f: &ng_kinds::SubField| {
        if let Some(v) = stated.remove(&f.id) {
            return (v, false);
        }
        let default = f.default.clone().unwrap_or(Value::Absent);
        let v = match cur.map(|r| r.fields.get(&f.id)) {
            Some(None) => def.read(f, None),
            Some(Some(raw)) if written.defaulted.contains(&f.id) || is_absent(raw) => def.read(f, Some(raw)),
            Some(Some(_)) | None => default,
        };
        let filled = v != Value::Absent;
        (v, filled)
    };
    def.fields.iter().map(|f| f.id).zip(def.fields.iter().map(value)).collect()
}

fn is_absent(raw: &Raw) -> bool {
    decode(raw) == Ok(Value::Absent)
}

/// The record a put leaves on its object. A field the object never stored, and the put does not
/// change, stays unstored, and so is not in it.
pub(crate) fn record(values: &Values, cur: Option<&Row>, changed: &[FieldId], older: Option<u64>) -> Written {
    let stored = |id: &FieldId| cur.is_none_or(|r| r.fields.contains_key(id)) || changed.contains(id);
    Written { defaulted: values.iter().filter(|(id, (_, dflt))| *dflt && stored(id)).map(|(id, _)| *id).collect(), shape: older }
}

/// Puts a changed record in a row's new values, and the one before in its old.
pub(crate) fn set_record(new: &Written, cur: &Fields, set: &mut Fields, old: &mut Fields) {
    if *new != Written::of(cur) {
        set.insert(WRITTEN, encode(&new.value()));
        old.insert(WRITTEN, cur.get(&WRITTEN).cloned().unwrap_or_else(|| encode(&Value::Absent)));
    }
}
