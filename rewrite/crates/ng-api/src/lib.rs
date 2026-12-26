//! The HTTP routes the conformance cases use. Plumbing only: a route takes the request's bearer
//! token and hands it, with the request, to `ng-authz` (reads) or `ng-admission` (writes), and
//! sends back the reply they make, a long read's while it is made.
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
use axum::http::{HeaderMap, Method, StatusCode, header};
use axum::response::{IntoResponse, Response};
use axum::routing::{MethodFilter, get, on, post};
use ng_admission::Admission;
use ng_apitypes::{Applied, BackupNow, NodeAdd, NodeAdded, NodeRemove, RestoreAsk, SignInAdmit, SignInEnd, path};
use ng_authz::{Answer, Read, Reads, Reply, come_again, refusal};
use ng_outside::Trust;
use ng_secrets::Secrets;
use ng_session::{NoOutput, Output, Sessions};
use ng_view::{Printed, Views, Wanted};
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
    trust: Trust,
    bundle: Option<u32>,
}

impl Api {
    /// The routes over admission and its reads, which share the server's credentials. `bundle`: the one
    /// that this program came in, for its figures.
    pub fn new(admission: Admission, secrets: Secrets, sessions: Option<Sessions>, views: Views, trust: Trust, bundle: Option<u32>) -> Api {
        Api { reads: admission.reads(), admission, secrets, sessions, views, trust, bundle }
    }
}

/// A request's body: as large as one entry may be, since a changeset carries its files' bytes.
const MAX_BODY: usize = 8 << 20;

type Q = Query<HashMap<String, String>>;

fn send((status, body): Reply) -> Response {
    let status = StatusCode::from_u16(status).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR);
    // A refusal for now says when to come again, in whole seconds and never too early.
    let again = body["retry_ms"].as_u64().filter(|_| status == StatusCode::TOO_MANY_REQUESTS).map(|ms| [(header::RETRY_AFTER, ms.div_ceil(1000).max(1))]);
    (status, again, axum::Json(body)).into_response()
}

/// A read's answer. A long one goes out in chunks while it is read, and one that is cut off ends its
/// connection without the last chunk.
fn found(read: Result<Answer, Reply>) -> Response {
    let body = match read {
        Ok(Answer::Whole(whole)) => Body::from(whole),
        Ok(Answer::Long(pieces)) => Body::from_stream(pieces),
        Err(refused) => return send(refused),
    };
    ([(header::CONTENT_TYPE, "application/json")], body).into_response()
}

/// The request's bearer token, or the reply for no token or an unknown one. A changed
/// credential file is enrolled first, so a token added a moment ago works at once.
async fn token(api: &Api, h: &HeaderMap) -> Result<String, Response> {
    let token = h
        .get(header::AUTHORIZATION)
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
                Ok(t) => found(api.reads.read(Read::$read, &t, &q).await),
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
    // Whoever may not do this is told that, and nothing of what the body should be.
    if let Err(r) = root_admin(&api, &t).await {
        return r;
    }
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

/// Ends a node, as the caller, who must be an admin of the root: admission judges that in its turn.
async fn node_remove(State(api): State<Api>, h: HeaderMap, body: Body) -> Response {
    let (t, body) = match token_and_body(&api, &h, body).await {
        Ok(both) => both,
        Err(r) => return r,
    };
    // Whoever may not do this is told that, and nothing of what the body should be.
    if let Err(r) = root_admin(&api, &t).await {
        return r;
    }
    let Ok(NodeRemove { name, request_id, plan }) = serde_json::from_slice(&body) else {
        return send(refusal(400, "A0400", "the body is a node's name and a request_id, and for a plan `\"plan\": true`"));
    };
    to_its_end(async move { api.admission.remove_node(&t, &name, request_id.to_string(), plan).await }).await
}

/// Lets in the browser that shows a code, as the caller. What is wrong with a body is not told in its
/// own words, since a code is in it.
async fn sign_in_admit(State(api): State<Api>, h: HeaderMap, body: Body) -> Response {
    let (t, body) = match token_and_body(&api, &h, body).await {
        Ok(both) => both,
        Err(r) => return r,
    };
    match serde_json::from_slice(&body) {
        Ok(SignInAdmit { code, request_id, plan }) => to_its_end(async move { api.admission.admit_sign_in(&t, code, request_id.0, plan).await }).await,
        Err(_) => send(refusal(400, "A0400", "the body is a code, a request_id, and plan if it is to say what it would do")),
    }
}

async fn sign_in_end(State(api): State<Api>, h: HeaderMap, body: Body) -> Response {
    let (t, body) = match token_and_body(&api, &h, body).await {
        Ok(both) => both,
        Err(r) => return r,
    };
    match serde_json::from_slice(&body) {
        Ok(SignInEnd { id, request_id }) => to_its_end(async move { api.admission.end_sign_in(&t, id.0, request_id.0).await }).await,
        Err(_) => send(refusal(400, "A0400", "the body is a sign-in's id and a request_id")),
    }
}

/// They are the root's, so the query names no tenant.
async fn sign_ins(State(api): State<Api>, h: HeaderMap) -> Response {
    match token(&api, &h).await {
        Ok(t) => found(api.reads.read(Read::SignIns, &t, &HashMap::from([("tenant".to_owned(), "root".to_owned())])).await),
        Err(r) => r,
    }
}

async fn status(State(api): State<Api>, h: HeaderMap, Query(q): Q) -> Response {
    let t = match token(&api, &h).await {
        Ok(t) => t,
        Err(r) => return r,
    };
    let (status, mut answer) = api.reads.status(&t, &q).await;
    if let (200, Some(figures)) = (status, answer.as_array_mut()) {
        figures.extend(api.secrets.figures().map(|(name, value)| json!({"name": name, "value": value.to_string()})));
        figures.extend(api.bundle.map(|n| json!({"name": "bundle", "value": n.to_string()})));
    }
    send((status, answer))
}

macro_rules! view_route {
    ($name:ident) => {
        async fn $name(State(api): State<Api>, h: HeaderMap, Query(q): Q) -> Response {
            match token(&api, &h).await {
                Ok(t) => send(api.views.$name(&api.reads, &t, &q).await),
                Err(r) => r,
            }
        }
    };
}

view_route!(outcomes);
view_route!(explain);
view_route!(problems);
view_route!(what_if);
view_route!(view);
view_route!(backups);

async fn backup_now(State(api): State<Api>, h: HeaderMap, body: Body) -> Response {
    let (t, body) = match token_and_body(&api, &h, body).await {
        Ok(both) => both,
        Err(r) => return r,
    };
    match serde_json::from_slice::<BackupNow>(&body) {
        Ok(ask) => send(api.views.backup_now(&api.reads, &t, ask).await),
        Err(e) => send(refusal(400, "A0400", &format!("the body is a tenant, a volume and the identity of an ask: {e}"))),
    }
}

async fn restore(State(api): State<Api>, h: HeaderMap, body: Body) -> Response {
    let (t, body) = match token_and_body(&api, &h, body).await {
        Ok(both) => both,
        Err(r) => return r,
    };
    match serde_json::from_slice::<RestoreAsk>(&body) {
        Ok(ask) => send(api.views.restore(&api.reads, &t, ask).await),
        Err(e) => send(refusal(400, "A0400", &format!("the body is a tenant and a volume, and the time, the run or the volumes that are meant: {e}"))),
    }
}

/// One line of JSON, which says what follows, and then an execution's output as it wrote it.
async fn logs(State(api): State<Api>, h: HeaderMap, Query(q): Q) -> Response {
    let t = match token(&api, &h).await {
        Ok(t) => t,
        Err(r) => return r,
    };
    let sessions = api.sessions.as_ref();
    let ask = |w: Wanted| async move {
        // Without sessions no node is ever heard.
        let of = async { sessions.ok_or(NoOutput::NodeAway)?.output(w.node, w.exec, w.from, w.most).await };
        match of.await {
            Ok(Output { from, bytes, ended }) => Ok(Printed { from, ended, bytes }),
            Err(NoOutput::NodeAway) => Err(refusal(503, "S0504", "the node that has the output is not heard now")),
            Err(NoOutput::Busy) => Err(come_again("Q0103", "the node is asked for as much output at once as it gives", 1000)),
            Err(NoOutput::NoAnswer) => Err(refusal(504, "S0505", "the node that has the output did not send it in time")),
        }
    };
    let (head, bytes) = match api.views.logs(&api.reads, &t, &q, ask).await {
        Ok(got) => got,
        Err(reply) => return send(reply),
    };
    match serde_json::to_vec(&head) {
        Ok(mut out) => {
            out.push(b'\n');
            out.extend(bytes);
            // The bytes are a tenant's own program's, and no browser is to take them for a page.
            let kind = [(header::CONTENT_TYPE, "application/octet-stream"), (header::X_CONTENT_TYPE_OPTIONS, "nosniff")];
            (kind, out).into_response()
        }
        Err(e) => send(refusal(500, "S0500", &e.to_string())),
    }
}

/// What a device needs to trust the cluster, for whoever has a token: a gateway gives the same root to
/// anyone.
async fn authority(State(api): State<Api>, h: HeaderMap) -> Response {
    if let Err(r) = token(&api, &h).await {
        return r;
    }
    let found = api.trust.authority().await.and_then(|a| serde_json::to_value(a).map_err(|e| e.to_string()));
    send(found.map_or_else(|e| refusal(500, "S0500", &e), |a| (200, a)))
}

/// The cluster's own operations: refused to all but a root admin, and not built.
async fn cluster_op(State(api): State<Api>, h: HeaderMap) -> Response {
    match token(&api, &h).await {
        Ok(t) => send(api.reads.cluster_op(&t).await),
        Err(r) => r,
    }
}

/// The routes whose types are in `ng-apitypes` and whose answers are not built. Each says so
/// (P0525), and only to whom it will answer: an admin of the root with a root token, as for the
/// cluster's own operations.
pub const NOT_BUILT: [(Method, &str); 2] = [(Method::POST, path::SECRET_ADOPT_PLAN), (Method::POST, path::SECRET_ADOPT_APPLY)];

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

async fn not_built(State(api): State<Api>, h: HeaderMap) -> Response {
    let t = match token(&api, &h).await {
        Ok(t) => t,
        Err(r) => return r,
    };
    if let Err(r) = root_admin(&api, &t).await {
        return r;
    }
    send(refusal(501, "P0525", "declared, not built: this release has the route and no answer for it"))
}

/// Makes the router and [`ROUTES`] from one list, so what goes over every route misses none.
macro_rules! routes {
    ($($method:ident $path:expr => $handler:ident;)*) => {
        /// Every route that is built, by its method and its path.
        pub const ROUTES: &[(&str, &str)] = &[$((stringify!($method), $path)),*];

        fn built(routes: Router<Api>) -> Router<Api> {
            routes$(.route($path, $method($handler)))*
        }
    };
}

routes! {
    post "/v1/apply" => apply;
    post "/v1/plan" => plan;
    post "/v1/approve" => approve;
    get "/v1/object" => object;
    get "/v1/objects" => objects;
    get "/v1/history" => history;
    get "/v1/referrers" => referrers;
    get "/v1/kinds" => kinds;
    get "/v1/changesets" => changesets;
    get "/v1/decisions" => decisions;
    get "/v1/diff" => diff;
    get "/v1/usage" => usage;
    get "/v1/files" => files;
    get "/v1/secret/list" => secret_list;
    post path::SECRET_APPLY => secret_apply;
    post path::SECRET_PLAN => secret_plan;
    get "/v1/status" => status;
    get path::CONTROLLERS => controllers;
    get path::OUTCOMES => outcomes;
    get path::EXPLAIN => explain;
    get path::PROBLEMS => problems;
    get path::WHAT_IF => what_if;
    get path::VIEW => view;
    get path::LOGS => logs;
    post path::BACKUP_NOW => backup_now;
    get path::BACKUPS => backups;
    post path::RESTORE => restore;
    get path::AUTHORITY => authority;
    post path::SIGN_IN_ADMIT => sign_in_admit;
    post path::SIGN_IN_END => sign_in_end;
    get path::SIGN_INS => sign_ins;
    post "/v1/snapshot" => cluster_op;
    post "/v1/restore/live" => cluster_op;
    post "/v1/volume/replace" => cluster_op;
    post "/v1/node/add" => node_add;
    post path::NODE_REMOVE => node_remove;
}

/// Every route.
pub fn router(api: Api) -> Router {
    let mut routes = Router::new();
    for (method, path) in NOT_BUILT {
        let filter = if method == Method::GET { MethodFilter::GET } else { MethodFilter::POST };
        routes = routes.route(path, on(filter, not_built));
    }
    built(routes).with_state(api)
}
