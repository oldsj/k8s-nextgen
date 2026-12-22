//! Authorisation. A read of a tenant's objects takes a `ReadProof`, and only this module can
//! make one: its fields are private, it has no public constructor, and it implements neither
//! `Default`, `Clone` nor `Deserialize`. A proof names one tenant, and the store's reads take
//! the tenant from the proof, so a proof for one tenant cannot read another. Its lifetime is
//! the caller's, so it cannot be kept past the request in a static or a cache.
//!
//! What this does not stop: code inside this module, `unsafe` code (forbidden in this crate by
//! `#![forbid(unsafe_code)]` in main.rs, not in other crates), and a public function here that
//! mints proofs too freely. The guarantee is that every proof passes through this file.

use crate::store::{Id, Snapshot};
use std::marker::PhantomData;

/// Who is asking, from the token. Made only here.
pub struct Actor {
    name: String,
    /// The tenant path the token may act in, with everything below it.
    scope: String,
}

impl Actor {
    pub fn name(&self) -> &str {
        &self.name
    }
}

/// The tokens the server accepts: one admin token for the root, as the conformance runner
/// needs.
pub struct Tokens {
    admin: String,
}

impl Tokens {
    pub fn new(admin: String) -> Tokens {
        Tokens { admin }
    }
    /// The actor a bearer token names, or none.
    pub fn actor(&self, bearer: &str) -> Option<Actor> {
        // A comparison that does not stop at the first differing byte.
        let (a, b) = (bearer.as_bytes(), self.admin.as_bytes());
        let same = a.len() == b.len() && a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0;
        same.then(|| Actor { name: "conformance".to_owned(), scope: "root".to_owned() })
    }
}

/// Proof that `actor` may read one tenant. Cannot be built outside this module.
pub struct ReadProof<'a> {
    tenant: Id,
    _actor: PhantomData<&'a Actor>,
}

impl ReadProof<'_> {
    pub fn tenant(&self) -> Id {
        self.tenant
    }
}

fn within(scope: &str, path: &str) -> bool {
    path == scope || path.strip_prefix(scope).is_some_and(|rest| rest.starts_with('/'))
}

/// Why a read was refused: the same answer as for a tenant that does not exist, so a token
/// below the root learns nothing of a tenant it may not read.
#[derive(Debug)]
pub struct NotFound;

/// A proof that `actor` may read the tenant at `path` in `view`.
pub fn may_read<'a>(actor: &'a Actor, view: &Snapshot, path: &str) -> Result<ReadProof<'a>, NotFound> {
    let tenant = view.tenant_id(path).ok_or(NotFound)?;
    if !within(&actor.scope, path) {
        return Err(NotFound);
    }
    Ok(ReadProof { tenant, _actor: PhantomData })
}

/// The same, for a tenant known by identity, as when a refusal would name an object there.
pub fn may_read_id<'a>(actor: &'a Actor, view: &Snapshot, tenant: Id) -> Option<ReadProof<'a>> {
    let path = view.tenant_path(tenant)?;
    within(&actor.scope, path).then_some(ReadProof { tenant, _actor: PhantomData })
}

/// Whether `actor` may apply a changeset to the tenant at `path`. Every write is to one tenant.
pub fn may_apply(actor: &Actor, view: &Snapshot, path: &str) -> Result<Id, NotFound> {
    let tenant = view.tenant_id(path).ok_or(NotFound)?;
    within(&actor.scope, path).then_some(tenant).ok_or(NotFound)
}
