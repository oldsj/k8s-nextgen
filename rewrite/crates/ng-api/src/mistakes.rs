//! The mistakes `checks/compile` makes on purpose, one a feature, each a way a handler could try
//! to read a tenant without the server's own credentials and a proof made for them inside
//! `ng-authz`. Each must fail to compile with its error code; without the features the crate
//! compiles.

#[cfg(feature = "mistake-proof-literal")]
pub fn proof_by_literal() {
    // E0422: the proof is private to ng-authz; there is no struct of that name to make here.
    let _ = ng_authz::ReadProof { actor: std::marker::PhantomData, reach: todo!(), target: todo!(), reader: todo!() };
}

#[cfg(feature = "mistake-proof-default")]
pub fn proof_by_default() -> ng_authz::ReadProof<'static> {
    // E0425 ("cannot find type"): the proof's type cannot be named here, so it cannot be made by
    // `Default` either.
    Default::default()
}

#[cfg(feature = "mistake-proof-kept")]
pub async fn proof_kept(api: &crate::Api, token: &str) -> bool {
    // E0624: a route is given no proof to keep. `prove` is private to ng-authz; the proof is
    // made and spent inside `Reads::read`.
    let who = ng_authz::Auth::open(std::path::Path::new("/nonexistent")).ok().and_then(|a| a.check(token));
    match who {
        Some(who) => api.reads.prove(Box::leak(Box::new(who)), &std::collections::HashMap::new()).await.is_ok(),
        None => false,
    }
}

#[cfg(feature = "mistake-own-auth")]
pub async fn own_auth(api: &crate::Api, q: &std::collections::HashMap<String, String>) -> Option<u16> {
    // E0624: a credential file of the handler's own, written, opened and asked for an actor,
    // buys no read. The reads check a token against the server's credentials only and take no
    // actor from a caller; the only way to a proof, `prove`, is private to ng-authz.
    let path = std::env::temp_dir().join("own-credentials");
    let token = ng_authz::add_token(&path, "anyone", "admin", "root", "never", None).ok()?;
    let auth = ng_authz::Auth::open(&path).ok()?;
    let who = auth.check(&token)?;
    let proof = api.reads.prove(&who, q).await.ok()?;
    api.reads.objects(&proof, q, todo!()).ok().map(|()| 200)
}

#[cfg(feature = "mistake-raw-read")]
pub fn raw_read(r: &dyn ng_storeapi::Reader) -> bool {
    // ng-api has no store crate among its dependencies: the store's reader cannot be named.
    r.point().index.0 > 0
}
