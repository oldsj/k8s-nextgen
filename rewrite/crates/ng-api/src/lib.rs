//! The HTTP routes the conformance cases use. Plumbing only: a route authenticates the bearer
//! token into an `Actor`, then hands the request to `ng-authz` (reads) or `ng-admission`
//! (writes) and sends back the reply they make.
//!
//! A read route asks `Reads::prove` for a `ReadProof` and passes it to the read; there is no
//! other way into a read. A write route passes the actor to admission, which authorises the
//! write inside its turn. This crate names no store crate (`checks/deps.sh`), so a handler
//! cannot read the store but through the authorisation crate, and `checks/compile` holds the
//! four ways a handler could try: a proof made by field literal, by `Default`, kept past its
//! actor, and a raw read named here.
#![forbid(unsafe_code)]

use axum::Router;
use axum::body::Bytes;
use axum::extract::{Query, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use ng_admission::Admission;
use ng_authz::{Actor, Auth, Reads, Reply, refusal};
use std::collections::HashMap;
use std::sync::Arc;

#[cfg(any(feature = "mistake-proof-literal", feature = "mistake-proof-default", feature = "mistake-proof-kept", feature = "mistake-raw-read"))]
mod mistakes;

/// What the routes share.
#[derive(Clone)]
pub struct Api {
    auth: Arc<Auth>,
    reads: Reads,
    admission: Admission,
}

impl Api {
    pub fn new(auth: Arc<Auth>, reads: Reads, admission: Admission) -> Api {
        Api { auth, reads, admission }
    }
}

type Q = Query<HashMap<String, String>>;

fn send((status, body): Reply) -> Response {
    let status = StatusCode::from_u16(status).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR);
    (status, axum::Json(body)).into_response()
}

/// The actor a request's bearer token is, or the reply for no token or an unknown one. A
/// changed credential file is enrolled first, so a token added a moment ago works at once.
async fn actor(api: &Api, h: &HeaderMap) -> Result<Actor, Response> {
    let token = h
        .get(axum::http::header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .map(str::trim)
        .unwrap_or("");
    if token.is_empty() {
        return Err(send(refusal(401, "A0100", "a request needs a bearer token")));
    }
    let who = api.auth.check(token).ok_or_else(|| send(refusal(401, "A0100", "the token is unknown or has expired")))?;
    api.admission.enrol().await.map_err(send)?;
    Ok(who)
}

macro_rules! read_route {
    ($name:ident, $method:ident) => {
        async fn $name(State(api): State<Api>, h: HeaderMap, Query(q): Q) -> Response {
            let who = match actor(&api, &h).await {
                Ok(a) => a,
                Err(r) => return r,
            };
            match api.reads.prove(&who, &q).await {
                Ok(proof) => send(api.reads.$method(&proof, &q).await),
                Err(r) => send(r),
            }
        }
    };
}

read_route!(object, object);
read_route!(objects, objects);
read_route!(history, history);
read_route!(referrers, referrers);
read_route!(kinds, kinds);
read_route!(changesets, changesets);
read_route!(decisions, decisions);
read_route!(diff, diff);
read_route!(usage, usage);
read_route!(secret_list, secrets);

macro_rules! write_route {
    ($name:ident, $method:ident) => {
        async fn $name(State(api): State<Api>, h: HeaderMap, body: Bytes) -> Response {
            match actor(&api, &h).await {
                Ok(who) => send(api.admission.$method(&who, &body).await),
                Err(r) => r,
            }
        }
    };
}

write_route!(apply, apply);
write_route!(plan, plan);
write_route!(approve, approve);

async fn secret_apply(State(api): State<Api>, h: HeaderMap, Query(q): Q, body: Bytes) -> Response {
    let who = match actor(&api, &h).await {
        Ok(a) => a,
        Err(r) => return r,
    };
    let (Some(tenant), Some(name)) = (q.get("tenant"), q.get("name")) else {
        return send(refusal(400, "A0400", "the query needs tenant and name"));
    };
    send(api.admission.secret_apply(&who, tenant, name, &body).await)
}

async fn status(State(api): State<Api>, h: HeaderMap) -> Response {
    match actor(&api, &h).await {
        Ok(who) => send(api.reads.status(&who).await),
        Err(r) => r,
    }
}

/// The cluster's own operations: refused to all but a root admin, and not built.
async fn cluster_op(State(api): State<Api>, h: HeaderMap) -> Response {
    match actor(&api, &h).await {
        Ok(who) => send(api.reads.cluster_op(&who).await),
        Err(r) => r,
    }
}

/// Every route.
pub fn router(api: Api) -> Router {
    Router::new()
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
        .route("/v1/secret/list", get(secret_list))
        .route("/v1/secret/apply", post(secret_apply))
        .route("/v1/status", get(status))
        .route("/v1/snapshot", post(cluster_op))
        .route("/v1/restore/live", post(cluster_op))
        .route("/v1/node/remove", post(cluster_op))
        .route("/v1/volume/replace", post(cluster_op))
        .route("/v1/secret/adopt/plan", post(cluster_op))
        .route("/v1/controllers", get(cluster_op))
        .with_state(api)
}
