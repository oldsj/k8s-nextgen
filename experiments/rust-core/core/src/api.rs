//! The HTTP API the conformance runner drives: apply, plan, object, changesets, status. The
//! JSON shapes are the first build's, as far as the cases read them.

use crate::admission::{self, Request};
use crate::authz::{self, Actor, Tokens};
use crate::kinds::{self, Kind, Value};
use crate::store::{Snapshot, Store};
use axum::Router;
use axum::body::Bytes;
use axum::extract::{Query, State};
use axum::http::{HeaderMap, StatusCode, header};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use serde_json::{Value as Json, json};
use std::collections::{BTreeMap, HashMap};
use std::sync::{Arc, Mutex};

pub struct Inner {
    pub store: Box<dyn Store>,
    pub kinds: BTreeMap<String, Kind>,
    pub tokens: Tokens,
    /// One writer at a time: admission reads the view the commit is made on.
    pub write: Mutex<()>,
}

pub type App = Arc<Inner>;

pub fn router(app: App) -> Router {
    Router::new()
        .route("/v1/apply", post(apply))
        .route("/v1/plan", post(plan))
        .route("/v1/object", get(object))
        .route("/v1/changesets", get(changesets))
        .route("/v1/status", get(status))
        .with_state(app)
}

fn reply(status: StatusCode, body: Json) -> Response {
    (status, [(header::CONTENT_TYPE, "application/json")], body.to_string()).into_response()
}

fn error(status: StatusCode, msg: String) -> Response {
    reply(status, json!({"error": msg}))
}

fn actor(app: &Inner, h: &HeaderMap) -> Result<Actor, Response> {
    h.get(header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .and_then(|t| app.tokens.actor(t))
        .ok_or_else(|| error(StatusCode::UNAUTHORIZED, "error[A0100] no token, or a token this server does not know".into()))
}

fn parse(body: &Bytes) -> Result<Request, Response> {
    serde_json::from_slice(body).map_err(|e| error(StatusCode::BAD_REQUEST, format!("the request is not a changeset: {e}")))
}

fn refused(rej: Vec<admission::Rejection>) -> Response {
    let text: Vec<String> = rej.iter().map(|r| format!("error[{}] {}: {}", r.code, r.object, r.message)).collect();
    reply(StatusCode::CONFLICT, json!({"error": text.join("\n"), "rejections": rej}))
}

async fn apply(State(app): State<App>, h: HeaderMap, body: Bytes) -> Response {
    let actor = match actor(&app, &h) {
        Ok(a) => a,
        Err(r) => return r,
    };
    let req = match parse(&body) {
        Ok(r) => r,
        Err(r) => return r,
    };
    let _w = app.write.lock().unwrap();
    let view = app.store.now();
    let Ok(tenant) = authz::may_apply(&actor, &view, &req.tenant) else {
        return error(StatusCode::NOT_FOUND, format!("no tenant {}", req.tenant));
    };
    let content = admission::content_hash(&req);
    if let Some(rid) = req.request_id
        && let Some(first) = view.request(rid)
    {
        if first.content != content {
            return refused(vec![admission::Rejection {
                code: admission::P_REQUEST_REUSED,
                object: String::new(),
                field: None,
                message: format!("request ID {rid} was used for other content, at index 1.{}", first.index),
            }]);
        }
        return reply(StatusCode::OK, admission::apply_reply(first.changeset, first.index, &first.objects, true));
    }
    let admitted = match admission::admit(&view, &app.kinds, &actor, tenant, &req.changeset) {
        Ok(a) => a,
        Err(rej) => return refused(rej),
    };
    if admitted.objects.is_empty() {
        return reply(StatusCode::OK, json!({"index": "0.0", "objects": [], "outcomes": 0, "unchanged": true}));
    }
    let index = view.index + 1;
    let (e, objects) = admission::entry(&admitted, index, actor.name(), req.request_id.map(|id| (id, content)), &req.tenant);
    let changeset = e.changeset.id;
    match app.store.commit(e) {
        Ok(index) => reply(StatusCode::OK, admission::apply_reply(changeset, index, &objects, false)),
        Err(err) => error(StatusCode::INTERNAL_SERVER_ERROR, format!("the store failed the entry: {err:?}")),
    }
}

async fn plan(State(app): State<App>, h: HeaderMap, body: Bytes) -> Response {
    let actor = match actor(&app, &h) {
        Ok(a) => a,
        Err(r) => return r,
    };
    let req = match parse(&body) {
        Ok(r) => r,
        Err(r) => return r,
    };
    let view = app.store.now();
    let Ok(tenant) = authz::may_apply(&actor, &view, &req.tenant) else {
        return error(StatusCode::NOT_FOUND, format!("no tenant {}", req.tenant));
    };
    let r = admission::admit(&view, &app.kinds, &actor, tenant, &req.changeset);
    reply(StatusCode::OK, admission::plan_reply(&view, &app.kinds, &r))
}

/// An index as the API writes it, "1.15", read back as its counter.
fn index_of(s: &str) -> Option<u64> {
    s.split_once('.').and_then(|(_, n)| n.parse().ok())
}

fn view_at(app: &Inner, q: &HashMap<String, String>) -> Result<Arc<Snapshot>, Response> {
    match q.get("at") {
        None => Ok(app.store.now()),
        Some(at) => index_of(at)
            .and_then(|i| app.store.at(i))
            .ok_or_else(|| error(StatusCode::BAD_REQUEST, format!("{at} is not an index of this store"))),
    }
}

async fn object(State(app): State<App>, h: HeaderMap, Query(q): Query<HashMap<String, String>>) -> Response {
    let actor = match actor(&app, &h) {
        Ok(a) => a,
        Err(r) => return r,
    };
    let view = match view_at(&app, &q) {
        Ok(v) => v,
        Err(r) => return r,
    };
    let (tenant, kind, name) = (q.get("tenant").map_or("", |s| s), q.get("kind").map_or("", |s| s), q.get("name").map_or("", |s| s));
    let not_found = || error(StatusCode::NOT_FOUND, format!("{kind} {name} in {tenant}: not found"));
    let Ok(proof) = authz::may_read(&actor, &view, tenant) else { return not_found() };
    let Some(row) = view.object(&proof, kind, name) else { return not_found() };
    let Some(k) = app.kinds.get(&row.kind) else { return not_found() };
    let fields: Vec<Json> = k
        .fields
        .iter()
        .map(|f| json!({"id": f.id, "name": f.name, "value": kinds::display(&f.ty, row.fields.get(&f.id).unwrap_or(&Value::Absent))}))
        .collect();
    let refs: Vec<Json> = row
        .refs
        .iter()
        .map(|r| {
            let mut x = json!({"field": r.field, "pos": r.pos, "name": r.name});
            if let Some(t) = r.target {
                x["target"] = json!(t);
            }
            x
        })
        .collect();
    reply(
        StatusCode::OK,
        json!({"id": row.id, "tenant": tenant, "tenant_id": row.tenant, "kind": row.kind, "name": row.name,
            "rev": format!("1.{}", row.rev), "index": format!("1.{}", row.index), "writer": row.writer,
            "changeset": row.changeset, "state": "live", "fields": fields, "refs": refs}),
    )
}

async fn changesets(State(app): State<App>, h: HeaderMap, Query(q): Query<HashMap<String, String>>) -> Response {
    let actor = match actor(&app, &h) {
        Ok(a) => a,
        Err(r) => return r,
    };
    let view = app.store.now();
    let tenant = q.get("tenant").map_or("", |s| s);
    let Ok(proof) = authz::may_read(&actor, &view, tenant) else {
        return error(StatusCode::NOT_FOUND, format!("no tenant {tenant}"));
    };
    let list: Vec<Json> = view
        .changesets(&proof)
        .iter()
        .map(|c| {
            let mut x = json!({"id": c.id, "writer": c.writer, "actor": c.writer, "diff_hash": c.diff_hash,
                "changes": c.changes, "outcomes": c.outcomes, "index": format!("1.{}", c.index)});
            if let Some(r) = c.request_id {
                x["request_id"] = json!(r);
            }
            x
        })
        .collect();
    reply(StatusCode::OK, Json::Array(list))
}

async fn status(State(app): State<App>, h: HeaderMap) -> Response {
    if let Err(r) = actor(&app, &h) {
        return r;
    }
    reply(StatusCode::OK, json!([{"name": "last", "value": app.store.last()}]))
}

// Mistakes: a proof made, or kept, outside the authorisation module. One feature each, because
// the compiler stops at the first phase that fails. None of the three compiles.
#[cfg(feature = "demo-forge")]
pub fn forge_literal(view: &Snapshot) -> authz::ReadProof<'static> {
    authz::ReadProof { tenant: view.root(), _actor: std::marker::PhantomData }
}

#[cfg(feature = "demo-forge-default")]
pub fn forge_default() -> authz::ReadProof<'static> {
    Default::default()
}

#[cfg(feature = "demo-forge-outlive")]
pub fn forge_outlive(view: &Snapshot) -> authz::ReadProof<'static> {
    let tokens = Tokens::new("t".into());
    let actor = tokens.actor("t").unwrap();
    authz::may_read(&actor, view, "root").unwrap()
}
