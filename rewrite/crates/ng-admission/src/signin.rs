//! Who is signed in at the gateways by a code (ADR 0025): a person lets in the browser that shows
//! one, as themselves, and ends that again. A changeset does neither.
//!
//! The code comes back in no answer, no refusal and no log. Its entry is a decision, since a
//! changeset has the hash of its diff, which reads show, and from that a code could be guessed
//! while it still lets a browser in.

use crate::enrol::tombstone;
use crate::eval::{Ids, Rejection, each};
use crate::{one_refusal, refused};
use ng_authz::{Actor, Auth, Catalog, ENDS_SIGN_IN, Reply, SIGNS_IN, id_text, rev_text, time, time_ms};
use ng_kinds::{Value, insert_fields};
use ng_model::{CODE_LEN, CODE_LETTERS, Fields, Hash, Id, Obligation, Op, Ref, RefSet, RowOp, State};
use serde_json::{Value as Json, json};
use sha2::{Digest, Sha256};

const KIND: &str = "sign_in";
/// The longest that a sign-in lasts.
const LIFE_MS: i64 = 12 * 3_600_000;
/// The most that one person has at a time.
const MOST: usize = 64;

/// What a person asks. A code lets a browser in until it is used, so this has no `Debug`.
pub(crate) enum Ask {
    /// With the code as it was typed.
    Admit(String),
    End(Id),
}

impl Ask {
    /// The request's content, by which the same request ID with another is told apart.
    pub fn content(&self) -> Hash {
        let doc = match self {
            Ask::Admit(code) => json!({"op": SIGNS_IN, "code": code}),
            Ask::End(id) => json!({"op": ENDS_SIGN_IN, "id": id_text(*id)}),
        };
        Hash(Sha256::digest(doc.to_string().as_bytes()).into())
    }
}

/// What an ask comes to: its entry's reason, row and references, and its answer.
pub(crate) struct Next {
    pub reason: &'static str,
    pub row: RowOp,
    pub refs: Vec<RefSet>,
    pub reply: Json,
}

/// Judges what a person asks at this read point, once they may ask it. Err: the refusal.
pub(crate) fn next(c: &Catalog<'_>, auth: &Auth, actor: &Actor, ask: &Ask, now: i64, ids: &mut dyn Ids) -> Result<Result<Next, Reply>, String> {
    match ask {
        Ask::Admit(typed) => admit(c, auth, actor, typed, now, ids),
        Ask::End(id) => end(c, actor, *id),
    }
}

fn admit(c: &Catalog<'_>, auth: &Auth, actor: &Actor, typed: &str, now: i64, ids: &mut dyn Ids) -> Result<Result<Next, Reply>, String> {
    let no = |code, message: String| Ok(Err(refused(&[Rejection { code, object: String::new(), kind: KIND.into(), field: Some("code".into()), message }])));
    let Some(code) = ng_model::typed_code(typed) else {
        let letters = String::from_utf8_lossy(CODE_LETTERS);
        return no(ng_kinds::codes::RANGE, format!("a code is the {CODE_LEN} letters that the sign-in page shows, each one of {letters}"));
    };
    let kind = c.kind_row(c.root, KIND)?.ok_or("there is no sign_in kind")?;
    let def = c.def(&kind)?;
    let me = c.get(actor.writer())?.ok_or("who asks is not in the store")?;
    let (mut held, mut live) = (false, 1);
    each(c, c.root, kind.id, |row| {
        let text = |field| crate::text_of(&def, &row, field);
        if text("ends").and_then(|t| time_ms(&t)).is_some_and(|ends| ends > now) {
            held |= text("code").as_ref() == Some(&code);
            live += usize::from(row.writer == me.id);
        }
        Ok(true)
    })?;
    if held {
        return no("P0408", "this code was admitted already, and a code lets in one browser, once: load the sign-in page again for a new one".into());
    }
    if live > MOST {
        return no("Q0105", format!("{} is signed in at {MOST} browsers, the most that one person may be: end one first", me.name));
    }
    let ends = auth.last_end(me.id).map_or(now + LIFE_MS, |last| last.min(now + LIFE_MS));
    // To the second, as the store has them.
    let ends = ends.div_euclid(1000) * 1000;
    let id = ids.fresh();
    let text = |of: String| Value::Str(of);
    let set = insert_fields(&def, &[("person", text(me.name.clone())), ("code", text(code)), ("made", text(time(now))), ("ends", text(time(ends)))]);
    let person = Ref { pos: 0, kind: me.kind, tenant: c.root, name: me.name.clone(), target: Some(me.id), obligation: Obligation::Dependency };
    let refs = vec![RefSet { from: id, field: def.field("person").ok_or("a sign_in has no person")?.id, refs: vec![person] }];
    let row = RowOp {
        op: Op::Insert,
        id,
        tenant: c.root,
        kind: kind.id,
        kind_rev: kind.rev,
        class: def.class,
        name: id_text(id),
        rev: 1,
        prev: 0,
        writer: me.id,
        target: None,
        set,
        old: Fields::new(),
    };
    Ok(Ok(Next { reason: SIGNS_IN, row, refs, reply: json!({"id": id_text(id), "person": me.name, "ends": ends, "live": live}) }))
}

/// A person ends their own alone. Another's ends with its time, at a gateway, or with their right.
fn end(c: &Catalog<'_>, actor: &Actor, id: Id) -> Result<Result<Next, Reply>, String> {
    let kind = c.kind_row(c.root, KIND)?.ok_or("there is no sign_in kind")?;
    let Some(row) = c.get(id)?.filter(|r| r.kind == kind.id && r.tenant == c.root && r.state == State::Live) else {
        return Ok(Err(one_refusal("P0205", &id_text(id), format!("there is no sign-in {}, or it has ended", id_text(id)))));
    };
    if row.writer != actor.writer() {
        return Ok(Err(one_refusal("P0401", &id_text(id), "it is another person's, and only they end it, or whoever takes their token away".into())));
    }
    let end = tombstone(&row, row.writer);
    let object = json!({"op": "retired", "kind": KIND, "name": row.name, "id": id_text(id), "rev": rev_text(end.rev)});
    Ok(Ok(Next { reason: ENDS_SIGN_IN, row: end, refs: Vec::new(), reply: json!({"objects": [object], "outcomes": 0}) }))
}
