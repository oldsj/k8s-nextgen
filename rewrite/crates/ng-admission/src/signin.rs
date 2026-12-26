//! Who is signed in at the gateways (ADR 0025): a person lets in the browser that shows a code, as
//! themselves, or an identity provider vouches for someone, who is then no person of the store,
//! whatever their name. A changeset does neither. Each person ends their own sign-ins, and the
//! root's administrators anyone's.
//!
//! The code comes back in no answer, no refusal and no log. Its entry is a decision, since a
//! changeset has the hash of its diff, which reads show, and from that a code could be guessed
//! while it still lets a browser in.

use crate::enrol::tombstone;
use crate::eval::{Ids, Rejection, each};
use crate::{Admission, Fresh, Refused, TRIES, one_refusal, own, refused, text_of};
use ng_authz::{Actor, Auth, Catalog, ENDS_SIGN_IN, Reply, SIGNS_IN, Sight, id_text, rev_text, time, time_ms};
use ng_kinds::{KindDef, Value, decode, insert_fields};
use ng_model::{Body, CODE_LEN, CODE_LETTERS, Fields, Gen, Hash, Id, Obligation, Op, Proposal, Ref, RefSet, Row, RowOp, State, Verdict, Vouch};
use ng_storeapi::StoreError;
use serde_json::{Value as Json, json};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::sync::{Mutex, PoisonError};

const KIND: &str = "sign_in";
/// The longest that a sign-in lasts.
pub(crate) const LIFE_MS: i64 = 12 * 3_600_000;
/// The most that one person has at a time.
const MOST: usize = 64;
/// The most that begin in [`HOUR_MS`] for one person of a provider's: each is an entry in the log
/// that someone with no right in the cluster causes.
const MOST_IN_AN_HOUR: usize = 20;
const HOUR_MS: i64 = 3_600_000;
/// The most that begin in an hour, and that are live, for everyone of a provider's together: one where
/// anybody may make an account, or that lies, has any number of people. Some hundreds of people with a
/// few browsers each do not come to either.
const ALL_IN_AN_HOUR: usize = 2_000;
const ALL_LIVE: usize = 4_000;
/// How many people are known. With no room for one more, whoever was away for so long is forgotten.
const KNOWN: usize = 10_000;
const KNOWN_MS: i64 = 30 * 24 * HOUR_MS;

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
        let text = |field| text_of(&def, &row, field);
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
    let row = begins(c, (&kind, &def), id, me.id, set);
    let mut reply = json!({"id": id_text(id), "person": me.name, "ends": ends, "live": live});
    let mut declared = false;
    each(c, c.root, c.kind_row(c.root, "identity_provider")?.ok_or("there is no identity_provider kind")?.id, |p| {
        declared |= p.state == State::Live;
        Ok(!declared)
    })?;
    if declared {
        reply["not_for_groups"] = json!(true);
    }
    Ok(Ok(Next { reason: SIGNS_IN, row, refs, reply }))
}

fn begins(c: &Catalog<'_>, (kind, def): (&Row, &KindDef), id: Id, writer: Id, set: Fields) -> RowOp {
    RowOp {
        op: Op::Insert,
        id,
        tenant: c.root,
        kind: kind.id,
        kind_rev: kind.rev,
        class: def.class,
        name: id_text(id),
        rev: 1,
        prev: 0,
        writer,
        target: None,
        set,
        old: Fields::new(),
    }
}

/// An issuer, and its own name for somebody.
type Person = (String, String);

/// Who began to sign in by a provider, and when, in milliseconds. It is in memory alone: a sign-in that
/// has ended is on no list of the store's.
#[derive(Default)]
pub struct Begun {
    /// Each time within the last hour.
    hour: HashMap<Person, Vec<i64>>,
    /// The first time and the last. With no room for one more, those who are here stay.
    known: HashMap<Person, (i64, i64)>,
}

/// The sign-ins by a provider that the store has live.
#[derive(Default)]
struct Live {
    theirs: usize,
    all: usize,
    /// One of theirs has been there for an hour.
    known: bool,
}

impl Begun {
    /// Why one more may not begin for somebody. A quarter of what all have together is kept for those
    /// who are known: who signed in an hour ago or earlier. So a flood of new people at a provider uses
    /// up the rest, and for an hour, until they are known too, keeps out nobody who was here before.
    fn refuses(&mut self, who: &Person, live: &Live, now: i64) -> Option<String> {
        self.hour.retain(|_, times| {
            times.retain(|at| at.saturating_add(HOUR_MS) > now);
            !times.is_empty()
        });
        let known = live.known || self.known.get(who).is_some_and(|(first, _)| first.saturating_add(HOUR_MS) <= now);
        let most = |all: usize| if known { all } else { all / 4 * 3 };
        if self.hour.get(who).is_some_and(|times| times.len() >= MOST_IN_AN_HOUR) {
            Some(format!("this person has signed in {MOST_IN_AN_HOUR} times within an hour, the most that one may"))
        } else if live.theirs >= MOST {
            Some(format!("this person is signed in at {MOST} browsers, the most that one may be: sign out at one first"))
        } else if self.hour.values().map(Vec::len).sum::<usize>() >= most(ALL_IN_AN_HOUR) {
            Some("too many people have signed in by the identity provider within an hour: try again later".into())
        } else if live.all >= most(ALL_LIVE) {
            Some("too many people are signed in by the identity provider: try again later".into())
        } else {
            None
        }
    }

    fn began(&mut self, who: Person, now: i64) {
        if self.known.len() >= KNOWN && !self.known.contains_key(&who) {
            self.known.retain(|_, (_, last)| last.saturating_add(KNOWN_MS) > now);
        }
        if self.known.len() < KNOWN || self.known.contains_key(&who) {
            self.known.entry(who.clone()).or_insert((now, now)).1 = now;
        }
        self.hour.entry(who).or_default().push(now);
    }
}

impl Admission {
    /// Signs in whom an identity provider vouched for. Whoever calls it has checked the provider's
    /// word, and keeps `begun`.
    pub async fn sign_in_by(&self, who: Vouch, begun: &Mutex<Begun>) -> Result<Id, Refused> {
        let fault = |message: String| Refused { code: "S0500", message };
        let busy = |e: StoreError| Refused { code: "S0503", message: format!("the store: {e:?}") };
        let over = |o: ng_authz::OverShare| Refused { code: "Q0101", message: format!("{} sign-ins wait", o.waiting) };
        // What is counted below does not change while this has the turn.
        let _turn = self.inner.writes.turn(&own("identity-provider"), None).await.map_err(over)?;
        let begun = || begun.lock().unwrap_or_else(PoisonError::into_inner);
        let key = (who.issuer.clone(), who.subject.clone());
        for _ in 0..TRIES {
            let made = self.evaluate(|r, (ms, _)| {
                let c = Catalog::open(r)?;
                if let Some(message) = begun().refuses(&key, &live(&c, &key, ms)?, ms) {
                    return Ok(Err(Refused { code: "Q0105", message }));
                }
                Ok(vouched(&c, &who, ms)?.map(|(id, entry)| (id, entry, ms)))
            });
            let Some(made) = made.await.map_err(busy)? else { continue };
            let (id, entry, ms) = made.map_err(fault)??;
            let done = self.inner.engine.commit(entry).await;
            // One whose fate is not known may be in the log.
            if done.as_ref().is_ok_and(|c| c.verdict == Verdict::Applied) || done.is_err() {
                begun().began(key.clone(), ms);
            }
            match done.map_err(busy)?.verdict {
                Verdict::Applied => return Ok(id),
                Verdict::FailedStale => continue,
                other @ (Verdict::Replayed | Verdict::FailedRequest | Verdict::FailedPrev | Verdict::FailedIdentity | Verdict::FailedName | Verdict::FailedHeld) => {
                    return Err(fault(format!("the store failed the entry: {other:?}")));
                }
            }
        }
        Err(Refused { code: "S0503", message: "the store kept moving under the evaluation".into() })
    }
}

fn live(c: &Catalog<'_>, (issuer, subject): &Person, now: i64) -> Result<Live, String> {
    let kind = c.kind_row(c.root, KIND)?.ok_or("there is no sign_in kind")?;
    let (def, mut live) = (c.def(&kind)?, Live::default());
    each(c, c.root, kind.id, |row| {
        let text = |field| text_of(&def, &row, field);
        let time = |field| text(field).and_then(|t| time_ms(&t));
        // A person of the store has no issuer.
        if let Some(of) = text("issuer").filter(|of| !of.is_empty())
            && time("ends").is_some_and(|ends| ends > now)
        {
            let theirs = of == *issuer && text("subject").as_ref() == Some(subject);
            live.all += 1;
            live.theirs += usize::from(theirs);
            live.known |= theirs && time("made").is_some_and(|made| made.saturating_add(HOUR_MS) <= now);
        }
        Ok(true)
    })?;
    Ok(live)
}

/// The entry that signs in whom a provider vouched for, as the platform's own, or why not. The row
/// names no person of the store, whoever has the same name there.
fn vouched(c: &Catalog<'_>, who: &Vouch, now: i64) -> Result<Result<(Id, Proposal), Refused>, String> {
    let kind_of = |name: &str| c.kind_row(c.root, name)?.ok_or_else(|| format!("there is no {name} kind"));
    let (kind, provider_kind) = (kind_of(KIND)?, kind_of("identity_provider")?);
    let (def, provider_def) = (c.def(&kind)?, c.def(&provider_kind)?);
    let release = c.find(c.root, kind_of("actor")?.id, "release")?.ok_or("there is no release actor")?.id;
    let is = |p: &Row| p.kind == provider_kind.id && p.state == State::Live && text_of(&provider_def, p, "issuer").as_ref() == Some(&who.issuer);
    let Some(provider) = c.get(who.provider)?.filter(is) else {
        return Ok(Err(Refused { code: "P0205", message: "the identity provider is declared no longer, or with another issuer".into() }));
    };
    let lasts = match provider_def.field("signed_in_for").and_then(|f| provider.fields.get(&f.id)).map(decode) {
        Some(Ok(Value::Int(ms))) => ms.min(LIFE_MS),
        Some(_) | None => LIFE_MS,
    };
    let mut ids = Fresh { ms: now };
    let (id, text, point) = (ids.fresh(), |of: &str| Value::Str(of.into()), c.reader().point());
    let set = insert_fields(&def, &[
        ("issuer", text(&who.issuer)),
        ("subject", text(&who.subject)),
        ("name", text(&who.name)),
        ("groups", Value::List(who.groups.iter().map(|g| text(g)).collect())),
        ("made", text(&time(now))),
        // To the second, as the store has them.
        ("ends", text(&time((now + lasts).div_euclid(1000) * 1000))),
    ]);
    let entry = Proposal {
        base: Some(point.change),
        generation: Gen(1),
        tenant: c.root,
        actor: release,
        body: Body::Decision { id: ids.fresh(), target: None, reason: SIGNS_IN.into(), read_at: point.index, reads: Vec::new(), declared: 0 },
        request: None,
        rows: vec![begins(c, (&kind, &def), id, release, set)],
        refs: Vec::new(),
    };
    Ok(Ok((id, entry)))
}

/// A person ends their own, and an administrator of the root anyone's: a person of a provider's has no
/// token that could be taken away.
fn end(c: &Catalog<'_>, actor: &Actor, id: Id) -> Result<Result<Next, Reply>, String> {
    let kind = c.kind_row(c.root, KIND)?.ok_or("there is no sign_in kind")?;
    let Some(row) = c.get(id)?.filter(|r| r.kind == kind.id && r.tenant == c.root && r.state == State::Live) else {
        return Ok(Err(one_refusal("P0205", &id_text(id), format!("there is no sign-in {}, or it has ended", id_text(id)))));
    };
    if row.writer != actor.writer() && !Sight::of(c, actor)?.root_admin(c) {
        return Ok(Err(one_refusal("P0401", &id_text(id), "it is another person's: they end it, or an administrator of the root does".into())));
    }
    let end = tombstone(&row, actor.writer());
    let object = json!({"op": "retired", "kind": KIND, "name": row.name, "id": id_text(id), "rev": rev_text(end.rev)});
    Ok(Ok(Next { reason: ENDS_SIGN_IN, row: end, refs: Vec::new(), reply: json!({"objects": [object], "outcomes": 0}) }))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn person(n: usize) -> Person {
        ("https://id.test".into(), n.to_string())
    }

    #[test]
    fn whoever_makes_new_people_keeps_out_none_who_is_known() {
        let (mut begun, none) = (Begun::default(), Live::default());
        begun.began(person(0), 0);
        // An hour later nobody of that one is left but who is known.
        let now = HOUR_MS;
        let mut made = 0;
        while begun.refuses(&person(made + 1), &none, now).is_none() {
            made += 1;
            begun.began(person(made), now);
        }
        assert_eq!(made, ALL_IN_AN_HOUR / 4 * 3);
        assert!(begun.refuses(&person(1), &none, now).is_some(), "one of the new people is no more known than the others");
        assert!(begun.refuses(&person(0), &none, now).is_none());
        // One whom the control plane does not remember is known by a sign-in that is there.
        assert!(begun.refuses(&person(made + 1), &Live { known: true, theirs: 1, all: 1 }, now).is_none());
        // What is kept for them has an end too.
        for n in made..ALL_IN_AN_HOUR {
            begun.began(person(n), now);
        }
        assert!(begun.refuses(&person(0), &none, now).is_some());
        assert!(begun.refuses(&person(made + 1), &none, now + HOUR_MS).is_none(), "an hour later");
    }

    #[test]
    fn of_those_that_are_live_some_are_for_who_is_known() {
        let live = |all, known| Live { theirs: 0, all, known };
        for (all, new, known) in [(ALL_LIVE / 4 * 3 - 1, true, true), (ALL_LIVE / 4 * 3, false, true), (ALL_LIVE, false, false)] {
            let may = |is| Begun::default().refuses(&person(1), &live(all, is), 0).is_none();
            assert_eq!((may(false), may(true)), (new, known), "with {all}");
        }
    }

    #[test]
    fn who_is_known_stays_so_when_there_is_no_room_for_more() {
        let mut begun = Begun::default();
        for n in 0..=KNOWN {
            begun.began(person(n), 0);
        }
        assert!(begun.known.len() == KNOWN && begun.known.contains_key(&person(0)) && !begun.known.contains_key(&person(KNOWN)));
        begun.began(person(0), KNOWN_MS - 1);
        begun.began(person(KNOWN), KNOWN_MS);
        assert_eq!(begun.known.len(), 2, "whoever was away for so long is forgotten");
    }
}
