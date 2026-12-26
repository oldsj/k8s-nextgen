//! The actor a token is, what it reaches, and the proof a read needs.
//!
//! An actor's reach is resolved at a read point from three things: its token's line (the tenant
//! path it holds on), the tenant enrolment bound that line to when it was first enrolled (the
//! actor object's `lines`), and the grant object enrolment wrote for the line. It reads a tenant
//! at or below its line's tenant while the line is bound to that tenant and has its grant; it
//! writes there while the grant is of admin. Both are tested by tenant identity up the tree, so
//! a tenant that does not exist and one outside the line fail the same test.
//!
//! An agent's reach is bounded by its person's (ADR 0022): in a tenant it holds the lower of its
//! own line's role and the best role the person's own lines in force give there, the person known
//! by identity. The person's lines are the file's at this request, and again in a write's turn.
//!
//! `ReadProof` is the only way into the reads of `Reads`, and it is private to this crate: it
//! is made inside `Reads::read` from the actor the request's token is and spent there. It has
//! private fields and no `Clone`, `Default` or `Deserialize`, and it borrows the actor it was
//! made for. `Sight` is the same test for admission, which reads unscoped and asks before it
//! names another tenant, its object or a figure of it, in an answer (`Sight::tell`).

use crate::catalog::Catalog;
use crate::creds::Auth;
use crate::{Reply, Role, id_text, refusal};
use ng_kinds::{Value, decode};
use ng_model::{Id, Row, State};
use ng_storeapi::Reader;
use std::collections::BTreeMap;
use std::marker::PhantomData;
use std::sync::Mutex;

/// A line in force: its key, as enrolment binds it to a tenant, its role and its tenant path.
#[derive(Clone, Debug)]
pub(crate) struct Held {
    pub key: Id,
    pub role: Role,
    pub path: String,
}

/// The actor a request's token is: the identity enrolment gave its line's person, the line
/// itself, and for an agent's token the agent's own identity and name, and the lines its person
/// holds. Only `Auth::check` and `Auth::again` make one.
#[derive(Debug)]
pub struct Actor {
    id: Id,
    person: String,
    line: Held,
    hash: String,
    writer: Id,
    agent: Option<String>,
    /// The person's own lines in force, for an agent's token: what bounds the agent.
    bound: Option<Vec<Held>>,
}

impl Actor {
    pub(crate) fn new(id: Id, person: String, line: Held, hash: String, writer: Id, agent: Option<String>, bound: Option<Vec<Held>>) -> Actor {
        Actor { id, person, line, hash, writer, agent, bound }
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
        &self.line.path
    }

    /// The actor as an answer to it names it: "PERSON", or "PERSON via AGENT".
    pub(crate) fn shown(&self) -> String {
        match &self.agent {
            Some(a) => format!("{} via {a}", self.person),
            None => self.person.clone(),
        }
    }

    /// The same for a row's field of a name's length. Where the two do not go in, the person stays,
    /// who answers for the agent.
    pub(crate) fn noted(&self) -> String {
        Some(self.shown()).filter(|s| s.len() <= 63).unwrap_or_else(|| self.person.clone())
    }

    /// Whether the token's lines, by their words alone, may let it write to a tenant path: what
    /// can be told before the turn, with no read of the store. Never false where
    /// `Sight::may_write` says yes, and no right is given by it.
    pub fn may_reach(&self, path: &str) -> bool {
        let holds = |l: &Held| matches_admin(l.role) && within(path, &l.path);
        holds(&self.line) && self.bound.as_ref().is_none_or(|lines| lines.iter().any(holds))
    }

    pub(crate) fn hash(&self) -> &str {
        &self.hash
    }
}

/// Whether a tenant path is `top` or below it.
fn within(path: &str, top: &str) -> bool {
    path.strip_prefix(top).is_some_and(|r| r.is_empty() || r.starts_with('/'))
}

/// The name of the grant enrolment writes for an actor's role on a tenant.
pub fn grant_name(role: Role, actor: Id, tenant: Id) -> String {
    let t = id_text(tenant);
    format!("{}-{}-{}", role.name(), id_text(actor), &t[t.len() - 12..])
}

/// A role on a tenant and everything below it.
#[derive(Clone, Debug)]
struct Part {
    top: Id,
    path: String,
    role: Role,
}

/// What an actor reaches at a read point. A person's token reaches one part, its line's; an
/// agent's as many as its person's lines leave of its own. Never empty.
#[derive(Clone, Debug)]
pub(crate) struct Reach {
    parts: Vec<Part>,
    /// Whether one part is the root's.
    pub root: bool,
}

impl Reach {
    /// The tenants it covers with all that is below them.
    pub fn tops(&self) -> impl Iterator<Item = Id> {
        self.parts.iter().map(|p| p.top)
    }

    /// Those of them where it may write, by the rule of [`Sight::may_write`].
    pub fn writes(&self) -> impl Iterator<Item = Id> {
        self.parts.iter().filter(|p| matches_admin(p.role)).map(|p| p.top)
    }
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

/// The tenants enrolment bound an actor's lines to: the actor object's `lines` holds each line's
/// key and the tenant its path named when the line was first enrolled. Empty for an actor that
/// is not live.
fn bindings(c: &Catalog<'_>, actor: Id) -> Result<BTreeMap<String, Value>, String> {
    let none = BTreeMap::new();
    let Some(ak) = c.find(c.root, c.kind_kind, "actor")? else { return Ok(none) };
    let Some(row) = c.get(actor)?.filter(|r| r.state == State::Live && r.kind == ak.id) else { return Ok(none) };
    let def = c.def(&ak)?;
    let Some(f) = def.field("lines") else { return Ok(none) };
    Ok(match row.fields.get(&f.id).map(decode) {
        Some(Ok(Value::Map(m))) => m,
        Some(Ok(Value::Absent | Value::Int(_) | Value::Bool(_) | Value::Str(_) | Value::List(_) | Value::Record(_))) | Some(Err(_)) | None => none,
    })
}

/// What an actor's lines give it at this read point: a part for each line whose tenant exists,
/// that is bound to that tenant (and not to one deleted since, though a new one has its path),
/// and that has its grant.
fn parts(c: &Catalog<'_>, actor: Id, lines: &[Held]) -> Result<Vec<Part>, String> {
    let bound = bindings(c, actor)?;
    let mut out = Vec::new();
    for l in lines {
        let Some(top) = c.tenant_id(&l.path)? else { continue };
        if bound.get(&id_text(l.key)) == Some(&Value::Str(id_text(top))) && granted(c, actor, top, l.role)? {
            out.push(Part { top, path: l.path.clone(), role: l.role });
        }
    }
    Ok(out)
}

fn lower(a: Role, b: Role) -> Role {
    match (a, b) {
        (Role::Admin, Role::Admin) => Role::Admin,
        (Role::Admin | Role::Reader, Role::Reader) | (Role::Reader, Role::Admin) => Role::Reader,
    }
}

/// An actor's reach, or None when it has none: its line gives it nothing, or it is an agent and
/// its person's lines give nothing where its own does.
pub(crate) fn reach(c: &Catalog<'_>, a: &Actor) -> Result<Option<Reach>, String> {
    let mut held = parts(c, a.id, std::slice::from_ref(&a.line))?;
    if let Some(lines) = &a.bound
        && let Some(own) = held.pop()
    {
        // Where a line of the person meets the agent's own, the deeper of the two tenants is
        // what both cover.
        let above = c.chain(own.top)?;
        for p in parts(c, a.writer, lines)? {
            let role = lower(own.role, p.role);
            if above.contains(&p.top) {
                held.push(Part { role, ..own.clone() });
            } else if c.chain(p.top)?.contains(&own.top) {
                held.push(Part { role, ..p });
            }
        }
    }
    let root = held.iter().any(|p| p.top == c.root);
    Ok((!held.is_empty()).then_some(Reach { parts: held, root }))
}

/// Whether an actor has a grant of a role on this tenant. Enrolment is the only writer of grants
/// (P0402); the fields are checked all the same.
fn granted(c: &Catalog<'_>, actor: Id, tenant: Id, role: Role) -> Result<bool, String> {
    let Some(gk) = c.find(c.root, c.kind_kind, "grant")? else { return Ok(false) };
    let Some(g) = c.find(c.root, gk.id, &grant_name(role, actor, tenant))? else { return Ok(false) };
    Ok(text_field(c, &gk, &g, "actor")? == Some(id_text(actor))
        && text_field(c, &gk, &g, "tenant")? == Some(id_text(tenant))
        && text_field(c, &gk, &g, "role")?.as_deref() == Some(role.name()))
}

/// Whether who gave an approval may still approve in a tenant: the person holds admin there by a
/// line in force, and so does the agent when an agent gave it. Both are known by identity.
pub fn may_approve(c: &Catalog<'_>, auth: &Auth, person: Id, agent: Option<Id>, tenant: Id) -> Result<bool, String> {
    let above = c.chain(tenant)?;
    for actor in [Some(person), agent].into_iter().flatten() {
        if !parts(c, actor, &auth.held(actor))?.iter().any(|p| matches_admin(p.role) && above.contains(&p.top)) {
            return Ok(false);
        }
    }
    Ok(true)
}

/// Whether a reach covers a tenant: the tenant is the top of one of its parts or below it.
pub(crate) fn covers(c: &Catalog<'_>, r: &Reach, tenant: Id) -> Result<bool, String> {
    let above = c.chain(tenant)?;
    Ok(r.parts.iter().any(|p| above.contains(&p.top)))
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
pub struct Sight {
    reach: Option<Reach>,
}

impl Sight {
    pub fn of(c: &Catalog<'_>, actor: &Actor) -> Result<Sight, String> {
        Ok(Sight { reach: reach(c, actor)? })
    }

    /// Whether the actor may read a tenant.
    pub fn sees(&self, c: &Catalog<'_>, tenant: Id) -> Result<bool, String> {
        match &self.reach {
            Some(r) => covers(c, r, tenant),
            None => Ok(false),
        }
    }

    /// The same of a tenant given with those above it, for a caller that has them in memory: it
    /// reads nothing, so how long it takes does not tell how deep that tenant is.
    pub fn sees_line(&self, mut line: impl Iterator<Item = Id>) -> bool {
        self.reach.as_ref().is_some_and(|r| line.any(|t| r.parts.iter().any(|p| p.top == t)))
    }

    /// What a refusal says of a tenant: `named` with the tenant's path when the actor may read
    /// the tenant, and `unnamed` when not. Every refusal that names a tenant, or gives a figure
    /// of one, says it through here, so a refusal never tells more of a tenant than a read would.
    pub fn tell(&self, c: &Catalog<'_>, tenant: Id, named: impl FnOnce(&str) -> String, unnamed: &str) -> Result<String, String> {
        if self.sees(c, tenant)? { Ok(named(&c.tenant_path(tenant)?)) } else { Ok(unnamed.to_owned()) }
    }

    /// Whether the actor may read objects of a kind: a secret object only through the root.
    pub fn sees_kind(&self, c: &Catalog<'_>, kind: Id) -> Result<bool, String> {
        Ok(self.reach.as_ref().is_some_and(|r| r.root) || !is_secret_kind(c, kind)?)
    }

    /// The write test, inside the admission turn: the actor holds admin on the tenant the path
    /// names or above it. A tenant that does not exist outside the actor's reach gets the same
    /// refusal as one that does; the test reads no more for one than the other.
    pub fn may_write(&self, path: &str) -> Result<(), Reply> {
        match &self.reach {
            Some(r) if r.parts.iter().any(|p| matches_admin(p.role) && within(path, &p.path)) => Ok(()),
            Some(_) | None => Err(no_write()),
        }
    }

    /// Whether the actor may let a browser in, and end that again: a person by a token of their own
    /// that holds on the root, a reader's too (ADR 0025). An agent lets in nobody as its person.
    pub fn may_sign_in(&self, actor: &Actor) -> Result<(), Reply> {
        if actor.agent().is_none() && self.reach.as_ref().is_some_and(|r| r.root) {
            return Ok(());
        }
        Err(refusal(403, "A0101", "only a person signs in a browser, or ends that: by a token of their own, not an agent's, that holds on the root"))
    }

    /// Whether the actor holds admin on the root through a root token.
    pub fn root_admin(&self, c: &Catalog<'_>) -> bool {
        self.reach.as_ref().is_some_and(|r| r.parts.iter().any(|p| p.top == c.root && matches_admin(p.role)))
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
