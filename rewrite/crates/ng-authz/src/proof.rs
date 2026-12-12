//! The actor a token is, what it reaches, and the proof a read needs.
//!
//! An actor's reach is resolved at a read point from two things: its token's line (the tenant
//! path it holds on) and the grant objects enrolment wrote for it there or above. It reads a
//! tenant at or below its line's tenant while a grant gives it a role; it writes there while a
//! grant gives it admin. Both are tested by tenant identity up the tree, so a tenant that does
//! not exist and one outside the line fail the same test after the same reads.
//!
//! `ReadProof` is the only way into the reads of `Reads`. It has private fields and no
//! `Clone`, `Default` or `Deserialize`; only this crate makes one, and it borrows the actor it
//! was made for, so it cannot outlive the request. `Sight` is the same test for admission,
//! which reads unscoped and asks before it names another tenant's object in an answer.

use crate::catalog::Catalog;
use crate::{Reply, Role, id_text, refusal};
use ng_kinds::{Value, decode};
use ng_model::{Id, Row, State};
use ng_storeapi::Reader;
use std::marker::PhantomData;
use std::sync::Mutex;

/// The actor a request's token is: the identity enrolment gave its line's person, the line's
/// tenant path and role. Only `Auth::check` makes one.
#[derive(Debug)]
pub struct Actor {
    id: Id,
    person: String,
    role: Role,
    line: String,
    hash: String,
}

impl Actor {
    pub(crate) fn new(id: Id, person: String, role: Role, line: String, hash: String) -> Actor {
        Actor { id, person, role, line, hash }
    }

    pub fn id(&self) -> Id {
        self.id
    }

    pub fn person(&self) -> &str {
        &self.person
    }

    /// The tenant path the token's line holds on.
    pub fn line(&self) -> &str {
        &self.line
    }

    pub(crate) fn hash(&self) -> &str {
        &self.hash
    }
}

/// The name of the grant enrolment writes for an actor's role on a tenant.
pub fn grant_name(role: Role, actor: Id, tenant: Id) -> String {
    let t = id_text(tenant);
    format!("{}-{}-{}", role.name(), id_text(actor), &t[t.len() - 12..])
}

/// What an actor reaches at a read point: the tenant its line holds on, and the best role a
/// grant on that tenant or above gives it there.
#[derive(Clone, Copy, Debug)]
pub(crate) struct Reach {
    pub top: Id,
    pub role: Role,
    pub root: bool,
}

fn text_field(c: &Catalog<'_>, kind: &Row, row: &Row, name: &str) -> Result<Option<String>, String> {
    let def = c.def(kind)?;
    let Some(f) = def.field(name) else { return Ok(None) };
    match row.fields.get(&f.id).map(decode) {
        Some(Ok(Value::Str(s))) => Ok(Some(s)),
        Some(Ok(Value::Absent | Value::Int(_) | Value::Bool(_) | Value::List(_) | Value::Map(_) | Value::Record(_))) | Some(Err(_)) | None => {
            Ok(None)
        }
    }
}

/// An actor's reach, or None when its line's tenant does not exist or no grant gives it a role.
/// The same lookups run whatever the answer.
pub(crate) fn reach(c: &Catalog<'_>, a: &Actor) -> Result<Option<Reach>, String> {
    let Some(top) = c.tenant_id(&a.line)? else { return Ok(None) };
    let Some(gk) = c.find(c.root, c.kind_kind, "grant")? else { return Ok(None) };
    let actor_text = id_text(a.id);
    let mut best: Option<Role> = None;
    for t in c.chain(top)? {
        for role in [Role::Admin, Role::Reader] {
            let Some(g) = c.find(c.root, gk.id, &grant_name(role, a.id, t))? else { continue };
            // Enrolment is the only writer of grants (P0402); the fields are checked all the same.
            let fits = text_field(c, &gk, &g, "actor")?.as_deref() == Some(actor_text.as_str())
                && text_field(c, &gk, &g, "tenant")?.as_deref() == Some(id_text(t).as_str())
                && text_field(c, &gk, &g, "role")?.as_deref() == Some(role.name());
            if fits {
                best = Some(match (best, role) {
                    (Some(Role::Admin), Role::Admin | Role::Reader) | (Some(Role::Reader) | None, Role::Admin) => Role::Admin,
                    (Some(Role::Reader) | None, Role::Reader) => Role::Reader,
                });
            }
        }
    }
    // A token never holds more than its line's role, whatever the person's other lines grant.
    let capped = |role: Role| match (role, a.role) {
        (Role::Admin, Role::Admin) => Role::Admin,
        (Role::Admin | Role::Reader, Role::Reader) | (Role::Reader, Role::Admin) => Role::Reader,
    };
    Ok(best.map(|role| Reach { top, role: capped(role), root: top == c.root }))
}

/// Whether a reach covers a tenant: the tenant is its top or below it.
pub(crate) fn covers(c: &Catalog<'_>, r: &Reach, tenant: Id) -> Result<bool, String> {
    Ok(c.chain(tenant)?.contains(&r.top))
}

/// What a read is of: a tenant, or an object named by its identity (and its tenant).
#[derive(Clone, Debug)]
pub(crate) enum Target {
    Tenant { id: Id, path: String },
    Object { row: Box<Row>, path: String },
}

/// The proof a read needs: the actor may read this tenant (or this object's tenant) at this
/// read point. Made only by `Reads::prove`; borrowed from the actor.
pub struct ReadProof<'a> {
    actor: PhantomData<&'a Actor>,
    pub(crate) reach: Reach,
    pub(crate) target: Target,
    pub(crate) reader: Mutex<Box<dyn Reader>>,
}

impl<'a> ReadProof<'a> {
    pub(crate) fn new(_actor: &'a Actor, reach: Reach, target: Target, reader: Box<dyn Reader>) -> ReadProof<'a> {
        ReadProof { actor: PhantomData, reach, target, reader: Mutex::new(reader) }
    }

    pub(crate) fn path(&self) -> &str {
        match &self.target {
            Target::Tenant { path, .. } | Target::Object { path, .. } => path,
        }
    }
}

/// Admission's test, at its own read point, of what an actor may see and write.
pub struct Sight<'a> {
    actor: &'a Actor,
    reach: Option<Reach>,
}

impl<'a> Sight<'a> {
    pub fn of(c: &Catalog<'_>, actor: &'a Actor) -> Result<Sight<'a>, String> {
        Ok(Sight { actor, reach: reach(c, actor)? })
    }

    /// Whether the actor may read a tenant.
    pub fn sees(&self, c: &Catalog<'_>, tenant: Id) -> Result<bool, String> {
        match &self.reach {
            Some(r) => covers(c, r, tenant),
            None => Ok(false),
        }
    }

    /// Whether the actor may read objects of a kind: a secret object only through the root.
    pub fn sees_kind(&self, c: &Catalog<'_>, kind: Id) -> Result<bool, String> {
        Ok(self.reach.is_some_and(|r| r.root) || !is_secret_kind(c, kind)?)
    }

    /// The write test, inside the admission turn: the tenant path is at or below the line's,
    /// and a grant gives the actor admin there. A tenant that does not exist outside the line
    /// gets the same refusal as one that does; the test reads no more for one than the other.
    pub fn may_write(&self, path: &str) -> Result<(), Reply> {
        let within = path == self.actor.line || path.strip_prefix(self.actor.line.as_str()).is_some_and(|r| r.starts_with('/'));
        match (within, self.reach.map(|r| r.role)) {
            (true, Some(Role::Admin)) => Ok(()),
            (true, Some(Role::Reader) | None) | (false, Some(Role::Admin | Role::Reader) | None) => Err(no_write()),
        }
    }

    /// Whether the actor holds admin on the root through a root token.
    pub fn root_admin(&self) -> bool {
        self.reach.is_some_and(|r| r.root && matches_admin(r.role))
    }
}

fn matches_admin(r: Role) -> bool {
    match r {
        Role::Admin => true,
        Role::Reader => false,
    }
}

/// The refusal of a write the token's line or role does not allow.
pub fn no_write() -> Reply {
    refusal(403, "A0101", "this token's line and role do not allow this request in that tenant")
}

/// Whether a kind object is the root's secret kind.
pub(crate) fn is_secret_kind(c: &Catalog<'_>, kind: Id) -> Result<bool, String> {
    Ok(c.find(c.root, c.kind_kind, "secret")?.is_some_and(|k| k.id == kind && k.state == State::Live))
}
