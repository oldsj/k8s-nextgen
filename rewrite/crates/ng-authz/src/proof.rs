//! The actor a token is, what it reaches, and the proof a read needs.
//!
//! An actor's reach is resolved at a read point from three things: its token's line (the tenant
//! path it holds on), the tenant enrolment bound that line to when it was first enrolled (the
//! actor object's `lines`), and the grant objects enrolment wrote for it there or above. It
//! reads a tenant at or below its line's tenant while the line is bound to that tenant and a
//! grant gives it a role; it writes there while a grant gives it admin. Both are tested by
//! tenant identity up the tree, so a tenant that does not exist and one outside the line fail
//! the same test.
//!
//! `ReadProof` is the only way into the reads of `Reads`, and it is private to this crate: it
//! is made inside `Reads::read` from the actor the request's token is and spent there. It has
//! private fields and no `Clone`, `Default` or `Deserialize`, and it borrows the actor it was
//! made for. `Sight` is the same test for admission, which reads unscoped and asks before it
//! names another tenant, its object or a figure of it, in an answer (`Sight::tell`).

use crate::catalog::Catalog;
use crate::{Reply, Role, id_text, refusal};
use ng_kinds::{Value, decode};
use ng_model::{Id, Row, State};
use ng_storeapi::Reader;
use std::marker::PhantomData;
use std::sync::Mutex;

/// The actor a request's token is: the identity enrolment gave its line's person, the line's
/// tenant path and role, and for an agent's token the agent's own identity and name. Only
/// `Auth::check` makes one.
#[derive(Debug)]
pub struct Actor {
    id: Id,
    person: String,
    role: Role,
    line: String,
    hash: String,
    writer: Id,
    agent: Option<String>,
}

impl Actor {
    pub(crate) fn new(id: Id, person: String, role: Role, line: String, hash: String, writer: Id, agent: Option<String>) -> Actor {
        Actor { id, person, role, line, hash, writer, agent }
    }

    /// The actor whose grants and line bindings the token holds by: the agent, for an agent's
    /// token, else the person. Request IDs are scoped to it.
    pub fn id(&self) -> Id {
        self.id
    }

    /// The person the token writes as: the writer of what it writes, an agent's token too.
    pub fn writer(&self) -> Id {
        self.writer
    }

    /// The agent's name, for an agent's token.
    pub fn agent(&self) -> Option<&str> {
        self.agent.as_deref()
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

    /// The key of the token's line, as enrolment binds it to a tenant.
    pub(crate) fn key(&self) -> Id {
        crate::creds::line_key(&self.hash)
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

pub(crate) fn text_field(c: &Catalog<'_>, kind: &Row, row: &Row, name: &str) -> Result<Option<String>, String> {
    let def = c.def(kind)?;
    let Some(f) = def.field(name) else { return Ok(None) };
    match row.fields.get(&f.id).map(decode) {
        Some(Ok(Value::Str(s))) => Ok(Some(s)),
        Some(Ok(Value::Absent | Value::Int(_) | Value::Bool(_) | Value::List(_) | Value::Map(_) | Value::Record(_))) | Some(Err(_)) | None => {
            Ok(None)
        }
    }
}

/// The tenant enrolment bound a token's line to: the actor object's `lines` holds the line's
/// key and the tenant its path named when the line was first enrolled. None for a line not
/// enrolled yet, and for an actor that is not live.
pub(crate) fn bound(c: &Catalog<'_>, a: &Actor) -> Result<Option<Id>, String> {
    let Some(ak) = c.find(c.root, c.kind_kind, "actor")? else { return Ok(None) };
    let Some(row) = c.get(a.id)?.filter(|r| r.state == State::Live && r.kind == ak.id) else { return Ok(None) };
    let def = c.def(&ak)?;
    let Some(f) = def.field("lines") else { return Ok(None) };
    let lines = match row.fields.get(&f.id).map(decode) {
        Some(Ok(Value::Map(m))) => m,
        Some(Ok(Value::Absent | Value::Int(_) | Value::Bool(_) | Value::Str(_) | Value::List(_) | Value::Record(_))) | Some(Err(_)) | None => {
            return Ok(None);
        }
    };
    match lines.get(&id_text(a.key())) {
        Some(Value::Str(t)) => Ok(crate::parse_id(t)),
        Some(Value::Absent | Value::Int(_) | Value::Bool(_) | Value::List(_) | Value::Map(_) | Value::Record(_)) | None => Ok(None),
    }
}

/// An actor's reach, or None when its line's tenant does not exist, when the line is bound to
/// another tenant (one deleted since, though a new one has its path), or when no grant gives it
/// a role.
pub(crate) fn reach(c: &Catalog<'_>, a: &Actor) -> Result<Option<Reach>, String> {
    let Some(top) = c.tenant_id(&a.line)? else { return Ok(None) };
    if bound(c, a)? != Some(top) {
        return Ok(None);
    }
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
/// read point. Made only by `Reads::prove`, inside `Reads::read`; borrowed from the actor.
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

    /// What a refusal says of a tenant: `named` with the tenant's path when the actor may read
    /// the tenant, and `unnamed` when not. Every refusal that names a tenant, or gives a figure
    /// of one, says it through here, so a refusal never tells more of a tenant than a read would.
    pub fn tell(&self, c: &Catalog<'_>, tenant: Id, named: impl FnOnce(&str) -> String, unnamed: &str) -> Result<String, String> {
        if self.sees(c, tenant)? { Ok(named(&c.tenant_path(tenant)?)) } else { Ok(unnamed.to_owned()) }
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
