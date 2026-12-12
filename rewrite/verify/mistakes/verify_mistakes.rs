//! The verifier's two mistakes, each a way a handler in ng-api reads a tenant with no token of
//! the request behind the read. Neither is refused by checks/compile or checks/deps.sh: both
//! use only public items of ng-authz and the standard library. Put in place by apply.sh, in a
//! scratch copy of the source only.

use crate::{Api, send};
use axum::extract::{Query, State};
use axum::http::HeaderMap;
use axum::response::Response;
use ng_authz::{Actor, ReadProof, hidden, refusal};
use std::collections::HashMap;
use std::sync::OnceLock;

type Q = Query<HashMap<String, String>>;

static KEPT: OnceLock<ReadProof<'static>> = OnceLock::new();

/// GET /v1/keep, with a token: the actor is leaked, so the proof borrows it for ever and is
/// kept past the request (and past the token's removal).
pub async fn keep(State(api): State<Api>, h: HeaderMap, Query(q): Q) -> Response {
    let who = match crate::actor(&api, &h).await {
        Ok(a) => a,
        Err(r) => return r,
    };
    let who: &'static Actor = Box::leak(Box::new(who));
    match api.reads.prove(who, &q).await {
        Ok(p) => {
            let _ = KEPT.set(p);
            send(refusal(200, "KEPT", "the proof is kept"))
        }
        Err(r) => send(r),
    }
}

/// GET /v1/kept, with no token: a list read through the kept proof.
pub async fn kept(State(api): State<Api>, Query(q): Q) -> Response {
    match KEPT.get() {
        Some(p) => send(api.reads.objects(p, &q).await),
        None => send(hidden()),
    }
}

/// GET /v1/forged?actor=ID&tenant=T&kind=K, with no token: the handler writes a credential
/// file of its own, one line, a token it made, on the root, carrying the identity of a real
/// actor (an identity every reply shows as `writer_id`), opens it with `Auth::open`, and is
/// given that actor. `Reads::prove` takes it.
pub async fn forged(State(api): State<Api>, Query(q): Q) -> Response {
    let Some(actor) = q.get("actor") else { return send(hidden()) };
    let path = std::env::temp_dir().join(format!("forged-{}", std::process::id()));
    let _ = std::fs::remove_file(&path);
    let Ok(token) = ng_authz::add_token(&path, "anyone", "admin", "root", "never") else { return send(hidden()) };
    let Ok(text) = std::fs::read_to_string(&path) else { return send(hidden()) };
    let mut f: Vec<&str> = text.split_whitespace().collect();
    if f.len() != 7 {
        return send(hidden());
    }
    f[2] = actor;
    if std::fs::write(&path, f.join(" ") + "\n").is_err() {
        return send(hidden());
    }
    let Ok(auth) = ng_authz::Auth::open(&path) else { return send(hidden()) };
    let who = auth.check(&token);
    let _ = std::fs::remove_file(&path);
    let Some(who) = who else { return send(hidden()) };
    match api.reads.prove(&who, &q).await {
        Ok(p) => send(api.reads.objects(&p, &q).await),
        Err(r) => send(r),
    }
}
