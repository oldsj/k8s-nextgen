//! The HTTP routes the conformance cases use. Plumbing only: a route authenticates the bearer
//! token, then hands the request to `ng-authz` (reads) or `ng-admission` (writes) and sends
//! back the reply they make. This crate names no store crate, so a handler cannot read the
//! store but through the authorisation crate.
#![forbid(unsafe_code)]

use axum::Router;
use axum::body::Bytes;
use axum::extract::{Query, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use ng_admission::Admission;
use ng_authz::{Auth, Caller, Reads, Reply, refusal};
use std::collections::HashMap;
use std::sync::Arc;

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

/// The caller a request's bearer token is, or the reply for no token or an unknown one.
fn caller(api: &Api, h: &HeaderMap) -> Result<Caller, Response> {
    let token = h
        .get(axum::http::header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .map(str::trim)
        .unwrap_or("");
    if token.is_empty() {
        return Err(send(refusal(401, "A0100", "a request needs a bearer token")));
    }
    api.auth.check(token).ok_or_else(|| send(refusal(401, "A0100", "the token is unknown or has expired")))
}

macro_rules! read_route {
    ($name:ident, $method:ident) => {
        async fn $name(State(api): State<Api>, h: HeaderMap, Query(q): Q) -> Response {
            match caller(&api, &h) {
                Ok(who) => send(api.reads.$method(&who, q).await),
                Err(r) => r,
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
read_route!(diff, diff);

macro_rules! write_route {
    ($name:ident, $method:ident) => {
        async fn $name(State(api): State<Api>, h: HeaderMap, body: Bytes) -> Response {
            match caller(&api, &h) {
                Ok(who) => send(api.admission.$method(&who, &body).await),
                Err(r) => r,
            }
        }
    };
}

write_route!(apply, apply);
write_route!(plan, plan);
write_route!(approve, approve);

async fn status(State(api): State<Api>, h: HeaderMap) -> Response {
    match caller(&api, &h) {
        Ok(_) => send(api.reads.status().await),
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
        .route("/v1/diff", get(diff))
        .route("/v1/status", get(status))
        .with_state(api)
}
