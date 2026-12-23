//! The HTTP routes the conformance cases use. Plumbing only: a route takes the request's bearer
//! token and hands it, with the request, to `ng-authz` (reads) or `ng-admission` (writes), and
//! sends back the reply they make.
//!
//! A route never holds an actor, a credential or a proof. Both crates check the token against
//! the server's own credentials, the one `Auth` admission enrols; a read route names its read
//! (`Reads::read`) and the proof is made and spent inside `ng-authz`. This crate names no store
//! crate (`checks/deps.sh`), so a handler cannot read the store but through the authorisation
//! crate, and `checks/compile` holds the ways a handler could try: a proof made by field literal
//! or by `Default`, a proof asked for and kept past its request, a credential file of its own
//! opened and its actor offered for a read, and a raw read named here.
#![forbid(unsafe_code)]

use axum::Router;
use axum::body::{Body, to_bytes};
use axum::extract::{Query, State};
use axum::http::{HeaderMap, Method, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::{MethodFilter, get, on, post};
use ng_admission::Admission;
use ng_apitypes::{Applied, NodeAdd, NodeAdded, path};
use ng_authz::{Read, Reads, Reply, refusal};
use ng_secrets::Secrets;
use ng_session::Sessions;
use ng_view::Views;
use serde_json::json;
use std::collections::HashMap;

#[cfg(any(
    feature = "mistake-proof-literal",
    feature = "mistake-proof-default",
    feature = "mistake-proof-kept",
    feature = "mistake-own-auth",
    feature = "mistake-raw-read"
))]
mod mistakes;

/// What the routes share.
#[derive(Clone)]
pub struct Api {
    reads: Reads,
    admission: Admission,
    secrets: Secrets,
    /// None where nodes have nothing to trust: behind a listener with no TLS, in a test build.
    sessions: Option<Sessions>,
    views: Views,
}

impl Api {
    /// The routes over admission and its reads, which share the server's credentials.
    pub fn new(admission: Admission, secrets: Secrets, sessions: Option<Sessions>, views: Views) -> Api {
        Api { reads: admission.reads(), admission, secrets, sessions, views }
    }
}

/// A request's body: as large as one entry may be, since a changeset carries its files' bytes.
const MAX_BODY: usize = 8 << 20;

type Q = Query<HashMap<String, String>>;

fn send((status, body): Reply) -> Response {
    let status = StatusCode::from_u16(status).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR);
    (status, axum::Json(body)).into_response()
}

/// The request's bearer token, or the reply for no token or an unknown one. A changed
/// credential file is enrolled first, so a token added a moment ago works at once.
async fn token(api: &Api, h: &HeaderMap) -> Result<String, Response> {
    let token = h
        .get(axum::http::header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .map(str::trim)
        .unwrap_or("");
    if token.is_empty() {
        return Err(send(refusal(401, "A0100", "a request needs a bearer token")));
    }
    api.admission.admit(token).await.map_err(send)?;
    Ok(token.to_owned())
}

/// A write's body, and the request's place among those its actor has in hand, which it keeps
/// until it is answered.
struct Held {
    body: Vec<u8>,
    _hand: ng_admission::Hand,
}

impl std::ops::Deref for Held {
    type Target = [u8];

    fn deref(&self) -> &[u8] {
        &self.body
    }
}

/// The token, and then the body: nobody is read from who has not said who they are, or who has
/// their share of requests in hand already.
async fn token_and_body(api: &Api, h: &HeaderMap, body: Body) -> Result<(String, Held), Response> {
    let token = token(api, h).await?;
    let hand = api.admission.hold(&token).map_err(send)?;
    match to_bytes(body, MAX_BODY).await {
        Ok(b) => Ok((token, Held { body: b.into(), _hand: hand })),
        Err(e) => Err(send(refusal(413, "A0400", &format!("the body cannot be read, or is longer than {MAX_BODY} bytes: {e}")))),
    }
}

macro_rules! read_route {
    ($name:ident, $read:ident) => {
        async fn $name(State(api): State<Api>, h: HeaderMap, Query(q): Q) -> Response {
            match token(&api, &h).await {
                Ok(t) => send(api.reads.read(Read::$read, &t, &q).await),
                Err(r) => r,
            }
        }
    };
}

read_route!(object, Object);
read_route!(objects, Objects);
read_route!(history, History);
read_route!(referrers, Referrers);
read_route!(kinds, Kinds);
read_route!(changesets, Changesets);
read_route!(decisions, Decisions);
read_route!(diff, Diff);
read_route!(usage, Usage);
read_route!(files, Files);
read_route!(secret_list, Secrets);

macro_rules! write_route {
    ($name:ident, $method:ident) => {
        async fn $name(State(api): State<Api>, h: HeaderMap, body: Body) -> Response {
            match token_and_body(&api, &h, body).await {
                Ok((t, body)) => send(api.admission.$method(&t, &body).await),
                Err(r) => r,
            }
        }
    };
}

write_route!(plan, plan);
write_route!(approve, approve);

/// A write that may bring values or take them away, which goes on to its end when its client is
/// gone. Ended between a value and its entry, it would leave a value that nobody can remove, and
/// after an entry that destroys or deletes, one that is to be gone.
async fn to_its_end(write: impl Future<Output = Reply> + Send + 'static) -> Response {
    send(tokio::spawn(write).await.unwrap_or_else(|_| refusal(500, "S0500", "the request ended with a fault")))
}

async fn apply(State(api): State<Api>, h: HeaderMap, body: Body) -> Response {
    match token_and_body(&api, &h, body).await {
        Ok((t, body)) => to_its_end(async move { api.admission.apply(&t, &body).await }).await,
        Err(r) => r,
    }
}

async fn secret_apply(State(api): State<Api>, h: HeaderMap, body: Body) -> Response {
    match token_and_body(&api, &h, body).await {
        Ok((t, body)) => to_its_end(async move { api.secrets.change(&api.admission, &t, &body, false).await }).await,
        Err(r) => r,
    }
}

async fn secret_plan(State(api): State<Api>, h: HeaderMap, body: Body) -> Response {
    match token_and_body(&api, &h, body).await {
        Ok((t, body)) => send(api.secrets.change(&api.admission, &t, &body, true).await),
        Err(r) => r,
    }
}

/// Puts the node in the store as the caller, who must be the root's admin for it, and answers with
/// the file that lets one machine join as it.
async fn node_add(State(api): State<Api>, h: HeaderMap, body: Body) -> Response {
    let (t, body) = match token_and_body(&api, &h, body).await {
        Ok(both) => both,
        Err(r) => return r,
    };
    let Ok(NodeAdd { name, request_id }) = serde_json::from_slice(&body) else {
        return send(refusal(400, "A0400", "the body is a node's name and a request_id"));
    };
    let Some(sessions) = &api.sessions else {
        return send(refusal(501, "P0525", "no node can join a control plane that speaks no TLS"));
    };
    let put = json!({"op": "put", "kind": "node", "name": name, "fields": {"actor": name}});
    let apply = json!({"tenant": "root", "request_id": request_id, "changeset": {"changes": [put]}}).to_string();
    let (status, answer) = api.admission.apply(&t, apply.as_bytes()).await;
    if status != 200 {
        return send((status, answer));
    }
    let added = match (sessions.join(&name).await, serde_json::from_value::<Applied>(answer)) {
        (Ok(Some(j)), Ok(applied)) => serde_json::to_value(NodeAdded { id: ng_apitypes::Id(j.node), index: applied.index, until: j.until, join: j.file }).map_err(|e| e.to_string()),
        (Ok(None), _) => return send(refusal(409, "P0528", &format!("node {name} has joined already, and a second machine cannot be it"))),
        (Err(e), _) => Err(e),
        (_, Err(e)) => Err(e.to_string()),
    };
    send(added.map_or_else(|e| refusal(500, "S0500", &e), |a| (200, a)))
}

async fn status(State(api): State<Api>, h: HeaderMap) -> Response {
    let t = match token(&api, &h).await {
        Ok(t) => t,
        Err(r) => return r,
    };
    let (status, mut answer) = api.reads.status(&t).await;
    if let (200, Some(figures)) = (status, answer.as_array_mut()) {
        figures.extend(api.secrets.figures().map(|(name, value)| json!({"name": name, "value": value.to_string()})));
    }
    send((status, answer))
}

/// The cluster's own operations: refused to all but a root admin, and not built.
async fn cluster_op(State(api): State<Api>, h: HeaderMap) -> Response {
    match token(&api, &h).await {
        Ok(t) => send(api.reads.cluster_op(&t).await),
        Err(r) => r,
    }
}

/// Whom a route answers.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Whom {
    /// Who has a token. What it may see is judged with the answer, when that is built.
    Known,
    /// An admin of the root with a root token, as for the cluster's own operations.
    RootAdmin,
}

/// The routes whose types are in `ng-apitypes` and whose answers are not built. Each says so
/// (P0525), and only to whom it will answer.
pub const NOT_BUILT: [(Method, &str, Whom); 8] = [
    (Method::GET, path::OUTCOMES, Whom::Known),
    (Method::GET, path::EXPLAIN, Whom::Known),
    (Method::GET, path::PROBLEMS, Whom::Known),
    (Method::GET, path::WHAT_IF, Whom::Known),
    (Method::GET, path::VIEW, Whom::Known),
    (Method::GET, path::LOGS, Whom::Known),
    (Method::POST, path::SECRET_ADOPT_PLAN, Whom::RootAdmin),
    (Method::POST, path::SECRET_ADOPT_APPLY, Whom::RootAdmin),
];

/// Err: the reply for whoever is no admin of the root with a root token. One who is gets 501 from
/// `ng-authz`, which has no answer of its own for an operation.
async fn root_admin(api: &Api, token: &str) -> Result<(), Response> {
    match api.reads.cluster_op(token).await {
        (501, _) => Ok(()),
        reply => Err(send(reply)),
    }
}

async fn controllers(State(api): State<Api>, h: HeaderMap) -> Response {
    let t = match token(&api, &h).await {
        Ok(t) => t,
        Err(r) => return r,
    };
    match root_admin(&api, &t).await {
        Ok(()) => send(api.views.controllers().await),
        Err(r) => r,
    }
}

async fn not_built(api: Api, h: HeaderMap, whom: Whom) -> Response {
    let t = match token(&api, &h).await {
        Ok(t) => t,
        Err(r) => return r,
    };
    if whom == Whom::RootAdmin
        && let Err(r) = root_admin(&api, &t).await
    {
        return r;
    }
    send(refusal(501, "P0525", "declared, not built: this release has the route and no answer for it"))
}

/// Every route.
pub fn router(api: Api) -> Router {
    let mut routes = Router::new();
    for (method, path, whom) in NOT_BUILT {
        let filter = if method == Method::GET { MethodFilter::GET } else { MethodFilter::POST };
        routes = routes.route(path, on(filter, move |State(api): State<Api>, h: HeaderMap| not_built(api, h, whom)));
    }
    routes
        .route("/v1/apply", post(apply))
        .route("/v1/plan", post(plan))
        .route("/v1/approve", post(approve))
        .route("/v1/object", get(object))
        .route("/v1/objects", get(objects))
        .route("/v1/history", get(history))
        .route("/v1/referrers", get(referrers))
        .route("/v1/kinds", get(kinds))
        .route("/v1/changesets", get(changesets))
        .route("/v1/decisions", get(decisions))
        .route("/v1/diff", get(diff))
        .route("/v1/usage", get(usage))
        .route("/v1/files", get(files))
        .route("/v1/secret/list", get(secret_list))
        .route(path::SECRET_APPLY, post(secret_apply))
        .route(path::SECRET_PLAN, post(secret_plan))
        .route("/v1/status", get(status))
        .route(path::CONTROLLERS, get(controllers))
        .route("/v1/snapshot", post(cluster_op))
        .route("/v1/restore/live", post(cluster_op))
        .route("/v1/node/remove", post(cluster_op))
        .route("/v1/volume/replace", post(cluster_op))
        .route("/v1/node/add", post(node_add))
        .with_state(api)
}
