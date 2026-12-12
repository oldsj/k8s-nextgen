//! The mistakes `checks/compile` makes on purpose, one a feature, each a way a handler could try
//! to read a tenant without a proof `Reads::prove` made. Each must fail to compile with its
//! error code; without the features the crate compiles.

#[cfg(feature = "mistake-proof-literal")]
pub fn proof_by_literal(_who: &ng_authz::Actor) -> ng_authz::ReadProof<'_> {
    // E0451: the proof's fields are private to ng-authz.
    ng_authz::ReadProof { actor: std::marker::PhantomData, reach: todo!(), target: todo!(), reader: todo!() }
}

#[cfg(feature = "mistake-proof-default")]
pub fn proof_by_default() -> ng_authz::ReadProof<'static> {
    // E0277: a proof has no Default.
    Default::default()
}

#[cfg(feature = "mistake-proof-kept")]
pub async fn proof_kept(api: &crate::Api, token: &str) -> Option<ng_authz::ReadProof<'static>> {
    // The proof borrows its actor, so it cannot outlive the request that holds the actor.
    let who = api.auth.check(token)?;
    api.reads.prove(&who, &std::collections::HashMap::new()).await.ok()
}

#[cfg(feature = "mistake-raw-read")]
pub fn raw_read(r: &dyn ng_storeapi::Reader) -> bool {
    // ng-api has no store crate among its dependencies: the store's reader cannot be named.
    r.point().index.0 > 0
}
