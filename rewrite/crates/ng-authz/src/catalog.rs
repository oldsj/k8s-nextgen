//! The catalog at one read point: the root, the kinds up a tenant's tree, tenant paths, and an
//! object as the API shows it. It reads through a reader it is lent and keeps none.
//!
//! The bootstrap entry is the store's first: its tenant is the root, the root's kind is the
//! tenant kind, and the tenant kind's kind is the kind that describes kinds. Nothing about
//! them is compiled in but their names.

use crate::id_text;
use ng_kinds::{KindDef, Value, Written, display, kind_kind, ref_paths};
use ng_model::{Body, FieldId, Id, Index, Row, State};
use ng_storeapi::{ReadError, Reader};
use serde_json::{Map, Value as Json, json};
use std::cell::RefCell;
use std::collections::HashMap;
use std::rc::Rc;

/// How many tenants deep below the root a tenant may be. Every walk up the tree reads once for
/// each level, and nearly every request makes one.
pub const MAX_TENANT_DEPTH: usize = 64;

/// An index as the API shows it: generation 1, then the index.
pub fn ix(i: Index) -> String {
    format!("1.{}", i.0)
}

/// A revision as the API shows it.
pub fn rev_text(rev: u64) -> String {
    format!("1.{rev}")
}

/// "1.42" or "42" as an index.
pub fn parse_index(s: &str) -> Option<Index> {
    let n = match s.split_once('.') {
        Some(("1", n)) => n,
        Some(_) => return None,
        None => s,
    };
    n.parse().ok().map(Index)
}

/// Whether a fault, which is passed up as its text, is that the reader was at its end: the store
/// ends one whose time is up, and any when its write-ahead log cannot be cut for the readers that
/// hold it. Asking the reader again would not do, since for a moment it may still answer.
pub fn ended(fault: &str) -> bool {
    fault.ends_with(&format!("{:?}", ReadError::Expired))
}

fn rd<T>(r: Result<T, ReadError>) -> Result<T, String> {
    r.map_err(|e| format!("the store's read failed: {e:?}"))
}

/// The catalog over one reader, unscoped: it reads every tenant. Only this crate and admission
/// hold one, each over a reader of its own; it cannot be opened from a crate that names no store
/// crate, since it needs a reader and no public item returns one.
pub struct Catalog<'a> {
    pub(crate) r: &'a dyn Reader,
    pub root: Id,
    pub tenant_kind: Id,
    pub kind_kind: Id,
    defs: RefCell<HashMap<(Id, u64), Rc<KindDef>>>,
    /// The kinds' rows it has read by identity. Nothing changes at its one read point, and whoever
    /// goes through a node's rows asks for the same two or three kinds each time.
    kinds: RefCell<HashMap<Id, Rc<Row>>>,
}

impl<'a> Catalog<'a> {
    /// The catalog of a reader. The bootstrap entry is the first entry a reader sees: on disk the
    /// store's own entries (its membership and the blank entry of a leader's start) come before
    /// it. At a read point before it the store held nothing, and the catalog finds nothing: its
    /// root and kinds are the zero identity, which no fresh identity is.
    pub fn open(r: &'a dyn Reader) -> Result<Catalog<'a>, String> {
        let (defs, kinds) = (RefCell::default(), RefCell::default());
        let Some(first) = first_entry(r)? else {
            let none = Id([0; 16]);
            return Ok(Catalog { r, root: none, tenant_kind: none, kind_kind: none, defs, kinds });
        };
        let root = first.tenant;
        let tenant_kind = rd(r.get(root))?.ok_or("the root tenant is missing")?.kind;
        let kind_kind = rd(r.get(tenant_kind))?.ok_or("the tenant kind is missing")?.kind;
        Ok(Catalog { r, root, tenant_kind, kind_kind, defs, kinds })
    }

    /// The reader the catalog was opened on: for admission, which reads unscoped by design.
    pub fn reader(&self) -> &'a dyn Reader {
        self.r
    }

    pub fn get(&self, id: Id) -> Result<Option<Row>, String> {
        rd(self.r.get(id))
    }

    pub fn find(&self, tenant: Id, kind: Id, name: &str) -> Result<Option<Row>, String> {
        rd(self.r.find(tenant, kind, name))
    }

    /// The tenant at a path from the root ("root/a/b"), live at the read point.
    pub fn tenant_id(&self, path: &str) -> Result<Option<Id>, String> {
        let mut parts = path.split('/');
        if parts.next() != Some("root") {
            return Ok(None);
        }
        let mut at = self.root;
        for seg in parts {
            match self.find(at, self.tenant_kind, seg)? {
                Some(row) if row.id != self.root => at = row.id,
                Some(_) | None => return Ok(None),
            }
        }
        Ok(Some(at))
    }

    /// A tenant's path, whatever its state.
    pub fn tenant_path(&self, id: Id) -> Result<String, String> {
        let mut names = Vec::new();
        let mut at = id;
        while at != self.root {
            let row = self.get(at)?.ok_or_else(|| format!("tenant {} is missing", id_text(at)))?;
            names.push(row.name);
            at = row.tenant;
            if names.len() > MAX_TENANT_DEPTH {
                return Err(format!("a tenant deeper than {MAX_TENANT_DEPTH}"));
            }
        }
        names.push("root".into());
        names.reverse();
        Ok(names.join("/"))
    }

    /// A tenant and those above it, nearest first.
    pub fn chain(&self, tenant: Id) -> Result<Vec<Id>, String> {
        let mut out = vec![tenant];
        let mut at = tenant;
        while at != self.root {
            at = self.get(at)?.ok_or("a tenant above is missing")?.tenant;
            out.push(at);
        }
        Ok(out)
    }

    /// The live kind object a name means in a tenant: the nearest up the tree.
    pub fn kind_row(&self, tenant: Id, name: &str) -> Result<Option<Row>, String> {
        for t in self.chain(tenant)? {
            if let Some(row) = self.find(t, self.kind_kind, name)? {
                return Ok(Some(row));
            }
        }
        Ok(None)
    }

    /// The definition a kind object's revision holds.
    pub fn def(&self, kind_row: &Row) -> Result<Rc<KindDef>, String> {
        let key = (kind_row.id, kind_row.rev);
        if let Some(d) = self.defs.borrow().get(&key) {
            return Ok(d.clone());
        }
        let d = Rc::new(self.read_def(kind_row)?);
        self.defs.borrow_mut().insert(key, d.clone());
        Ok(d)
    }

    /// The same, and not kept: for an answer that goes through every kind there is.
    pub(crate) fn read_def(&self, kind_row: &Row) -> Result<KindDef, String> {
        if kind_row.id == self.kind_kind {
            return Ok(kind_kind());
        }
        KindDef::from_fields(&kind_row.fields).map_err(|e| format!("kind {}: {e}", kind_row.name))
    }

    /// An object's kind at the read point: its kind object's current revision and definition.
    pub fn kind_of(&self, row: &Row) -> Result<(Rc<Row>, Rc<KindDef>), String> {
        let known = self.kinds.borrow().get(&row.kind).cloned();
        let k = match known {
            Some(k) => k,
            None => {
                let k = Rc::new(self.get(row.kind)?.ok_or_else(|| format!("the kind of {} is missing", row.name))?);
                self.kinds.borrow_mut().insert(row.kind, Rc::clone(&k));
                k
            }
        };
        let d = self.def(&k)?;
        Ok((k, d))
    }

    /// A kind revision as the API names it: the kind object's identity and revision.
    pub fn kind_rev_text(kind: Id, rev: u64) -> String {
        format!("{}/{rev}", id_text(kind))
    }

    /// Where a reference to a kind is looked for from a tenant: the root for a kind whose
    /// objects live only there, else the tenant itself.
    pub fn ref_scope(&self, from_tenant: Id, target_kind: &Row) -> Result<Id, String> {
        if target_kind.id == self.kind_kind {
            return Ok(self.root);
        }
        Ok(if self.def(target_kind)?.root_only { self.root } else { from_tenant })
    }

    /// A field's reference path as the API names it: "calls", or "mounts.volume".
    pub(crate) fn ref_field_name(def: &KindDef, field: FieldId) -> String {
        let Some(f) = def.by_id(field) else { return format!("field {}", field.0) };
        let mut paths = Vec::new();
        ref_paths(&f.ty, "", &mut paths);
        format!("{}{}", f.name, paths.first().map_or("", String::as_str))
    }

    /// Where in its referrer a reference sits: "calls[0]" or "mounts[0].volume".
    pub fn through(def: &KindDef, field: FieldId, pos: u32) -> String {
        let Some(f) = def.by_id(field) else { return format!("field {}[{pos}]", field.0) };
        let mut paths = Vec::new();
        ref_paths(&f.ty, "", &mut paths);
        format!("{}[{pos}]{}", f.name, paths.first().map_or("", String::as_str))
    }

    /// Whether no read gives a field, not to a reader of the root either: a sign-in's code, which lets
    /// a browser in for whoever admits it (ADR 0025).
    pub(crate) fn is_unread(&self, kind: &Row, field: &str) -> bool {
        kind.tenant == self.root && kind.name == "sign_in" && field == "code"
    }

    /// Whether a field is given as it is stored to a reader of the root alone. What a diagnosis rests on,
    /// and the copy of it in an outcome, may name a node, a gateway or another tenant's workload. The
    /// views tell each reader what of it is theirs.
    pub(crate) fn is_for_root(&self, kind: &Row, field: &str) -> bool {
        kind.tenant == self.root && matches!((kind.name.as_str(), field), ("diagnosis", "facts") | ("outcome", "evidence"))
    }

    /// A row's field values in a definition: every field the definition has, a value the row
    /// lacks being what the field reads unset (a kind change that adds a field rewrites nothing).
    pub fn values(def: &KindDef, row: &Row) -> Vec<(FieldId, String, Value)> {
        def.fields
            .iter()
            .map(|f| (f.id, f.name.clone(), def.read(f, row.fields.get(&f.id))))
            .collect()
    }

    fn state_text(s: State) -> &'static str {
        match s {
            State::Live => "live",
            State::Retiring => "retiring",
            State::Retired => "retired",
        }
    }

    /// The short form of an object, as a referrers list shows it.
    pub(crate) fn brief(&self, row: &Row) -> Result<Json, String> {
        let kind = self.get(row.kind)?.map(|k| k.name).unwrap_or_default();
        Ok(json!({
            "kind": kind,
            "name": row.name,
            "id": id_text(row.id),
            "tenant": self.tenant_path(row.tenant)?,
            "state": Self::state_text(row.state),
        }))
    }

    /// An object as the API shows it, in its kind's revision at the read point. A field nobody
    /// set is marked `default`, with the default a new object gets today where that is another
    /// (ADR 0002); `written_in` is the kind revision whose shape its writer used. A reference
    /// whose target the reader may not see (`sees`, given the target's tenant and kind) is shown
    /// by name and tenant, its identity withheld. `root`: the reader reads the root.
    pub(crate) fn render(&self, row: &Row, root: bool, sees: &dyn Fn(Id, Id) -> Result<bool, String>) -> Result<Json, String> {
        let (krow, def) = self.kind_of(row)?;
        let written = Written::of(&row.fields);
        let fields: Vec<Json> = def
            .fields
            .iter()
            .filter(|f| !self.is_unread(&krow, &f.name))
            .map(|f| {
                if !root && self.is_for_root(&krow, &f.name) {
                    return json!({"id": f.id.0, "name": f.name, "value": Json::Null, "withheld": true});
                }
                let stored = row.fields.get(&f.id);
                let v = def.read(f, stored);
                let mut m = json!({"id": f.id.0, "name": f.name, "value": display(&f.ty, &v)});
                if written.defaulted.contains(&f.id) || stored.is_none() && v != Value::Absent {
                    m["default"] = json!(true);
                    let today = f.default.clone().unwrap_or(Value::Absent);
                    if today != v {
                        m["default_today"] = display(&f.ty, &today);
                    }
                }
                m
            })
            .collect();
        let mut refs = Vec::new();
        if row.state != State::Retired {
            for rr in rd(self.r.refs_from(row.id))? {
                let mut m = Map::new();
                m.insert("field".into(), json!(Self::ref_field_name(&def, rr.field)));
                m.insert("pos".into(), json!(rr.r.pos));
                m.insert("name".into(), json!(rr.r.name));
                m.insert("tenant".into(), json!(self.tenant_path(rr.r.tenant)?));
                if sees(rr.r.tenant, rr.r.kind)? {
                    m.insert("target".into(), json!(rr.r.target.map(id_text)));
                } else {
                    m.insert("withheld".into(), json!(true));
                }
                refs.push(Json::Object(m));
            }
        }
        let writer = self.get(row.writer)?.map(|w| w.name).unwrap_or_default();
        let mut m = Map::new();
        m.insert("id".into(), json!(id_text(row.id)));
        m.insert("tenant".into(), json!(self.tenant_path(row.tenant)?));
        m.insert("tenant_id".into(), json!(id_text(row.tenant)));
        m.insert("kind".into(), json!(krow.name));
        m.insert("kind_id".into(), json!(id_text(krow.id)));
        m.insert("kind_rev".into(), json!(Self::kind_rev_text(krow.id, krow.rev)));
        m.insert("written_in".into(), json!(Self::kind_rev_text(krow.id, written.shape.unwrap_or(row.kind_rev))));
        m.insert("name".into(), json!(row.name));
        m.insert("rev".into(), json!(rev_text(row.rev)));
        m.insert("index".into(), json!(ix(row.index)));
        m.insert("writer".into(), json!(writer));
        m.insert("writer_id".into(), json!(id_text(row.writer)));
        if let Some(e) = rd(self.r.entry(row.index))?
            && let Body::Changeset { id, .. } = e.body
        {
            m.insert("changeset".into(), json!(id_text(id)));
        }
        m.insert("state".into(), json!(Self::state_text(row.state)));
        m.insert("fields".into(), Json::Array(fields));
        m.insert("refs".into(), Json::Array(refs));
        Ok(Json::Object(m))
    }
}

/// The first entry a reader sees, walking up from index 1 past the store's own entries.
fn first_entry(r: &dyn Reader) -> Result<Option<ng_model::EntryRow>, String> {
    for i in 1..=r.point().index.0 {
        if let Some(e) = rd(r.entry(Index(i)))? {
            return Ok(Some(e));
        }
    }
    Ok(None)
}

/// The index of the newest entry a reader sees, at or below its read point: the store's own
/// entries (a blank entry at each leader's start, a membership change) are not counted, so a
/// restart that writes nothing else leaves it where it was.
pub(crate) fn last_entry(r: &dyn Reader) -> Result<Index, String> {
    let mut i = r.point().index.0;
    while i > 0 {
        if rd(r.entry(Index(i)))?.is_some() {
            break;
        }
        i -= 1;
    }
    Ok(Index(i))
}
