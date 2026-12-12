//! Every read the API makes, each checked against the caller's grants before it answers.

use crate::catalog::{Catalog, ix, parse_index};
use crate::erase::{Opener, boxed};
use crate::{Caller, Reply, hidden, id_text, parse_id, refusal};
use ng_kinds::{Value, display};
use ng_model::{Body, Id, Index, Page, Paged, Row, State, Verdict};
use ng_storeapi::{ReadError, Reader, Store, StoreError};
use serde_json::{Value as Json, json};
use std::collections::{BTreeMap, HashMap};
use std::sync::Arc;

type Query = HashMap<String, String>;

/// Why a read gives no answer: hidden (missing, or not the caller's to read), a bad request,
/// or a fault of the store.
enum Fail {
    Hidden,
    Bad(String),
    Fault(String),
}

impl From<String> for Fail {
    fn from(s: String) -> Fail {
        Fail::Fault(s)
    }
}

fn reply(r: Result<Json, Fail>) -> Reply {
    match r {
        Ok(j) => (200, j),
        Err(Fail::Hidden) => hidden(),
        Err(Fail::Bad(m)) => refusal(400, "A0400", &m),
        Err(Fail::Fault(m)) => refusal(500, "S0500", &m),
    }
}

fn rd<T>(r: Result<T, ReadError>) -> Result<T, Fail> {
    r.map_err(|e| Fail::Fault(format!("the store's read failed: {e:?}")))
}

/// Every item of a paged read.
fn all<T>(mut page: impl FnMut(Page) -> Result<Paged<T>, ReadError>) -> Result<Vec<T>, Fail> {
    let mut out = Vec::new();
    let mut after = None;
    loop {
        let p = rd(page(Page { after: after.take(), limit: 0 }))?;
        out.extend(p.items);
        match p.next {
            Some(n) => after = Some(n),
            None => return Ok(out),
        }
    }
}

fn need<'q>(q: &'q Query, k: &str) -> Result<&'q str, Fail> {
    q.get(k).map(String::as_str).ok_or_else(|| Fail::Bad(format!("the query needs {k}")))
}

/// The reads, with the store boxed behind them.
#[derive(Clone)]
pub struct Reads {
    store: Arc<dyn Opener>,
}

impl Reads {
    /// The one public item with a store type parameter.
    pub fn new<S: Store>(store: Arc<S>) -> Reads {
        Reads { store: boxed(store) }
    }

    async fn reader(&self, at: Option<&String>) -> Result<Box<dyn Reader>, Fail> {
        let r = match at {
            Some(s) => {
                let i = parse_index(s).ok_or_else(|| Fail::Bad(format!("at {s:?} is not an index")))?;
                self.store.at(i).await
            }
            None => self.store.latest().await,
        };
        r.map_err(|e| match e {
            StoreError::NotYet => Fail::Bad("that index is not applied yet".into()),
            StoreError::NotLeader { .. } | StoreError::Unknown | StoreError::TooLarge | StoreError::Busy | StoreError::Stopped => {
                Fail::Fault(format!("the store cannot read: {e:?}"))
            }
        })
    }

    /// Runs a read off the async threads, with a catalog of the reader.
    async fn run(
        &self,
        at: Option<&String>,
        f: impl FnOnce(&Catalog<'_>) -> Result<Json, Fail> + Send + 'static,
    ) -> Reply {
        let r = match self.reader(at).await {
            Ok(r) => r,
            Err(e) => return reply(Err(e)),
        };
        let out = tokio::task::spawn_blocking(move || {
            let c = Catalog::open(&*r)?;
            f(&c)
        })
        .await;
        match out {
            Ok(r) => reply(r),
            Err(e) => refusal(500, "S0500", &format!("a read panicked: {e}")),
        }
    }

    pub async fn status(&self) -> Reply {
        self.run(None, |c| {
            let p = c.r.point();
            Ok(json!([{"name": "last", "value": ix(p.index)}, {"name": "change", "value": ix(p.change)}]))
        })
        .await
    }

    pub async fn object(&self, who: &Caller, q: Query) -> Reply {
        let who = who.clone();
        let at = q.get("at").cloned();
        self.run(at.as_ref(), move |c| {
            let row = target(c, &who, &q)?;
            Ok(c.render(&row)?)
        })
        .await
    }

    pub async fn objects(&self, who: &Caller, q: Query) -> Reply {
        let who = who.clone();
        let at = q.get("at").cloned();
        self.run(at.as_ref(), move |c| {
            let path = need(&q, "tenant")?;
            let t = readable_tenant(c, &who, path)?;
            let kind = c.kind_row(t, need(&q, "kind")?)?.ok_or(Fail::Hidden)?;
            let rows = all(|p| c.r.list(t, kind.id, p))?;
            let out: Result<Vec<Json>, String> = rows.iter().map(|r| c.render(r)).collect();
            Ok(Json::Array(out?))
        })
        .await
    }

    pub async fn history(&self, who: &Caller, q: Query) -> Reply {
        let who = who.clone();
        self.run(None, move |c| {
            let row = target(c, &who, &q)?;
            let revs = all(|p| c.r.history(row.id, p))?;
            let out: Result<Vec<Json>, String> = revs.iter().map(|r| c.render(r)).collect();
            Ok(Json::Array(out?))
        })
        .await
    }

    pub async fn referrers(&self, who: &Caller, q: Query) -> Reply {
        let who = who.clone();
        let at = q.get("at").cloned();
        self.run(at.as_ref(), move |c| {
            let row = target(c, &who, &q)?;
            let mut referrers = Vec::new();
            for rr in all(|p| c.r.refs_to(row.id, p))? {
                let Some(from) = c.get(rr.from)? else { continue };
                let (_, def) = c.kind_of(&from)?;
                let mut b = c.brief(&from)?;
                if let Json::Object(m) = &mut b {
                    m.insert("through".into(), json!(Catalog::through(&def, rr.field, rr.r.pos)));
                }
                referrers.push(b);
            }
            Ok(json!({
                "object": c.brief(&row)?,
                "index": ix(c.r.point().index),
                "total": referrers.len(),
                "referrers": referrers,
                "decisions": [],
                "truncated": false,
            }))
        })
        .await
    }

    pub async fn kinds(&self, who: &Caller, q: Query) -> Reply {
        let who = who.clone();
        let at = q.get("at").cloned();
        self.run(at.as_ref(), move |c| {
            let path = need(&q, "tenant")?;
            let t = readable_tenant(c, &who, path)?;
            let mut by_name: BTreeMap<String, Json> = BTreeMap::new();
            for tenant in c.chain(t)? {
                for k in all(|p| c.r.list(tenant, c.kind_kind, p))? {
                    if by_name.contains_key(&k.name) || k.state != State::Live {
                        continue;
                    }
                    let def = c.def(&k)?;
                    let mut m = def.to_json();
                    m.insert("id".into(), json!(c.kind_rev_text(&k)));
                    m.insert("kind_id".into(), json!(id_text(k.id)));
                    m.insert("name".into(), json!(k.name));
                    m.insert("tenant".into(), json!(c.tenant_path(tenant)?));
                    m.insert("n".into(), json!(k.rev));
                    by_name.insert(k.name.clone(), Json::Object(m));
                }
            }
            Ok(json!({"tenant": path, "index": ix(c.r.point().index), "kinds": by_name.into_values().collect::<Vec<_>>()}))
        })
        .await
    }

    pub async fn changesets(&self, who: &Caller, q: Query) -> Reply {
        let who = who.clone();
        self.run(None, move |c| {
            let path = need(&q, "tenant")?;
            let t = readable_tenant(c, &who, path)?;
            let mut out = Vec::new();
            for i in 1..=c.r.point().index.0 {
                let Some(e) = rd(c.r.entry(Index(i)))? else { continue };
                if e.tenant != t || e.verdict != Verdict::Applied {
                    continue;
                }
                let (id, diff, changes) = match &e.body {
                    Body::Changeset { id, diff, changes, .. } => (*id, *diff, *changes),
                    Body::Bootstrap { .. } | Body::Decision { .. } | Body::Finalize { .. } => continue,
                };
                let writer = c.get(e.actor)?.map(|w| w.name).unwrap_or_default();
                let mut m = serde_json::Map::new();
                m.insert("id".into(), json!(id_text(id)));
                m.insert("writer".into(), json!(writer));
                m.insert("writer_id".into(), json!(id_text(e.actor)));
                m.insert("actor".into(), json!(writer));
                if let Some(r) = e.request {
                    m.insert("request_id".into(), json!(id_text(r)));
                }
                m.insert("diff_hash".into(), json!(format!("sha256:{}", hex(&diff.0))));
                m.insert("changes".into(), json!(changes));
                m.insert("outcomes".into(), json!(changes));
                m.insert("index".into(), json!(ix(e.index)));
                out.push(Json::Object(m));
            }
            Ok(Json::Array(out))
        })
        .await
    }

    pub async fn diff(&self, who: &Caller, q: Query) -> Reply {
        let who = who.clone();
        let to_q = q.get("to").cloned();
        let from_q = q.get("from").cloned();
        let Some(from_s) = from_q else { return reply(Err(Fail::Bad("the query needs from".into()))) };
        let from_r = match self.reader(Some(&from_s)).await {
            Ok(r) => r,
            Err(e) => return reply(Err(e)),
        };
        self.run(to_q.as_ref(), move |c| {
            let path = need(&q, "tenant")?;
            let t = readable_tenant(c, &who, path)?;
            let before = Catalog::open(&*from_r)?;
            let from = before.r.point().index;
            let to = c.r.point().index;
            if from > to {
                return Err(Fail::Bad("from is after to".into()));
            }
            let mut ids: Vec<Id> = Vec::new();
            let mut after = from;
            'feed: loop {
                let batch = rd(c.r.changed(after, 1000))?;
                if batch.is_empty() {
                    break;
                }
                for ch in &batch {
                    if ch.index > to {
                        break 'feed;
                    }
                    after = ch.index;
                    if ch.tenant == t && !ids.contains(&ch.id) {
                        ids.push(ch.id);
                    }
                }
            }
            let mut objects = Vec::new();
            for id in ids {
                let old = before.get(id)?.filter(|r| r.state != State::Retired);
                let Some(new) = c.get(id)? else { continue };
                let (krow, def) = c.kind_of(&new)?;
                let op = match (&old, new.state) {
                    (None, State::Retired) => continue,
                    (None, State::Live | State::Retiring) => "insert",
                    (Some(_), State::Retired) => "retire",
                    (Some(_), State::Live | State::Retiring) => "update",
                };
                let olds: HashMap<_, Value> =
                    old.as_ref().map(|o| Catalog::values(&def, o).into_iter().map(|(id, _, v)| (id, v)).collect()).unwrap_or_default();
                let mut fields = Vec::new();
                for (fid, name, v) in Catalog::values(&def, &new) {
                    let ty = def.by_id(fid).map(|f| &f.ty);
                    let Some(ty) = ty else { continue };
                    match olds.get(&fid) {
                        Some(o) if *o == v => {}
                        Some(o) => fields.push(json!({"id": fid.0, "name": name, "old": display(ty, o), "new": display(ty, &v)})),
                        None if old.is_none() => fields.push(json!({"id": fid.0, "name": name, "new": display(ty, &v)})),
                        None => fields.push(json!({"id": fid.0, "name": name, "old": Json::Null, "new": display(ty, &v)})),
                    }
                }
                objects.push(json!({"op": op, "kind": krow.name, "name": new.name, "id": id_text(id), "fields": fields}));
            }
            Ok(json!({"tenant": path, "from": {"index": ix(from)}, "to": {"index": ix(to)}, "objects": objects}))
        })
        .await
    }
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

/// The tenant at a path, when the caller may read it; hidden otherwise, missing or not.
fn readable_tenant(c: &Catalog<'_>, who: &Caller, path: &str) -> Result<Id, Fail> {
    if !who.may_read(path) {
        return Err(Fail::Hidden);
    }
    c.tenant_id(path)?.ok_or(Fail::Hidden)
}

/// The object a query names, by `id` (any state) or by `tenant`, `kind` and `name` (live), when
/// the caller may read its tenant.
fn target(c: &Catalog<'_>, who: &Caller, q: &Query) -> Result<Row, Fail> {
    if let Some(id) = q.get("id") {
        let id = parse_id(id).ok_or_else(|| Fail::Bad(format!("id {id:?} is not an identity")))?;
        let row = c.get(id)?.ok_or(Fail::Hidden)?;
        if !who.may_read(&c.tenant_path(row.tenant)?) {
            return Err(Fail::Hidden);
        }
        return Ok(row);
    }
    let path = need(q, "tenant")?;
    let t = readable_tenant(c, who, path)?;
    let kind = c.kind_row(t, need(q, "kind")?)?.ok_or(Fail::Hidden)?;
    c.find(t, kind.id, need(q, "name")?)?.ok_or(Fail::Hidden)
}
