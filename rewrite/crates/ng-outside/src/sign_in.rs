//! The controller of sign-in: the key that gateways sign their cookies with, what a gateway's node
//! says of it, what an identity provider says of itself, the routes that wait for a node that signs
//! people in, and the end of who signed out, whose time is over or whose provider is declared no
//! longer (ADR 0025).

use crate::cluster::SYSTEM;
use crate::own::{Own, Told, object, read};
use crate::provider;
use ng_control::{Answer, Clock, Controller, Decision, DecisionRow, Make, Now, SIGN_IN_KEY, Seen, Until, View, rev_text, time, time_ms};
use ng_decide::certificates::{KeyNow, key};
use ng_nodeproto::v1::{Delivers, GatewayPhase, Reason};
use serde_json::{Value as Json, json};

/// Why the description of a provider was not taken.
const UNREAD: [&str; 4] = ["R0601", "R0602", "R0603", "R0604"];
/// After a first failure, and after many.
const AGAIN_MS: i64 = 60_000;
const AGAIN_LAST_MS: i64 = 3_600_000;
const NO_SIGN_IN: &str = "R0212";
const NO_ADDRESS: &str = "R0704";
const NO_PORT: &str = "R0705";
const KEY_TAKEN: &str = "R0706";

pub(crate) struct SignIn;

impl Controller for SignIn {
    fn name(&self) -> &'static str {
        "sign-in"
    }

    fn decide(&self, v: &View<'_>, now: Now) -> Answer {
        match v.object().kind.as_str() {
            "gateway" => gateway(v, now),
            "identity_provider" => identity_provider(v, now),
            "route" => route(v),
            "sign_in" => signed_in(v, now),
            _ => Answer::Nothing { why: "nothing is done for it".into() },
        }
    }
}

fn gateway(v: &View<'_>, now: Now) -> Answer {
    let g = v.object();
    let own = Own::of(v, "sign-in", SIGN_IN_KEY.into(), None);
    let signs_in = g.live() && !g.text("sign_in_host").is_empty();
    let (mut address, mut port, mut other) = (None, None, None);
    let phase = v.gateway();
    if let Some(GatewayPhase::Failed(fault)) = phase {
        if let Reason::AddressMissing { addresses } = &fault.reason {
            let has: Vec<String> = addresses.iter().map(ToString::to_string).collect();
            address = Some(json!({"gateway": g.name, "node": g.text("node"), "address": g.text("address"), "addresses": has.join(", ")}));
        } else if let Reason::PortTaken { port: taken } = &fault.reason {
            port = Some(json!({"gateway": g.name, "node": g.text("node"), "port": taken.to_string()}));
        } else {
            other = Some(fault.detail.as_ref().map(ToString::to_string).unwrap_or_default());
        }
    }
    let mut told = Told::new(v);
    // What its node said last stands while the node is not heard.
    if phase.is_some() || !g.live() {
        told.is(NO_ADDRESS, address);
        told.is(NO_PORT, port);
    }
    told.is(KEY_TAKEN, (signs_in && own.key.taken).then(|| json!({"gateway": g.name, "secret": own.name})));
    if let Some(write) = told.write("what its node says of it, and its key") {
        return write;
    }
    if !signs_in {
        return Answer::Nothing { why: other.map_or("it signs nobody in".into(), |why| format!("its node cannot serve it: {why}")) };
    }
    match key(&own.key, v.period(SYSTEM), ng_decide::certificates::Now { wall: now.wall, running: now.running }) {
        KeyNow::Taken => Answer::Nothing { why: own.taken() },
        KeyNow::Make => {
            let reads = [Some(g), own.row].into_iter().flatten().map(read).collect();
            Answer::Write(Decision { reason: "a key for the cookies of who signs in".into(), reads, rows: Vec::new(), own: vec![own.next(Make::Bytes32, None)] })
        }
        KeyNow::Look => Answer::Step { system: SYSTEM, step: own.step(json!({})), why: "the key of the cookies is to be looked for".into() },
        KeyNow::Rest { until } => Answer::Wait { until: vec![Until::Time { at: until, clock: Clock::Wall }], why: "the key of the cookies was lost twice just now, and another is made then".into() },
        KeyNow::There { until, .. } => Answer::Wait { until: vec![Until::Time { at: until, clock: Clock::Running }], why: "the key of the cookies is there, and is looked for again".into() },
    }
}

/// What a provider says of itself is read again when that is due. What it said last stays in use until
/// another reading holds, so one that is away for a while loses nobody the way in.
fn identity_provider(v: &View<'_>, now: Now) -> Answer {
    let (p, row) = (v.object(), v.its("provider_metadata").next());
    let write = |reason: &str, change| {
        let reads = [Some(p), row].into_iter().flatten().map(read).collect();
        Answer::Write(Decision { reason: reason.into(), reads, rows: vec![change], own: Vec::new() })
    };
    let mut told = Told::new(v);
    if !p.live() {
        UNREAD.into_iter().for_each(|code| told.is(code, None));
        let end = || row.map(|r| write("the provider is declared no longer", DecisionRow::End { id: r.id, prev: r.rev }));
        return told.write("the provider is declared no longer").or_else(end).unwrap_or_else(|| Answer::Nothing { why: "it is declared no longer".into() });
    }

    let (issuer, rev) = (p.text("issuer"), rev_text(p.rev));
    // One that was changed is read at once: what was counted is of the one before.
    let counted = row.filter(|r| r.text("attempt_rev") == rev);
    let (failures, due) = counted.map_or((0, 0), |r| (r.int("failures"), r.int("due_ms")));
    let step = json!({"issuer": issuer, "ca": p.text("ca"), "rev": rev});
    let took = v.took(provider::SYSTEM).filter(|t| t.step == step);
    let holds = took.filter(|t| t.said["read"].is_object());
    let failed = took.filter(|_| holds.is_none()).map(|t| match (t.unanswered(), t.said["code"].as_str()) {
        (None, Some(code)) => (code, t.said["facts"].clone()),
        (why, _) => ("R0601", json!({"url": issuer, "error": why.unwrap_or("it gave no answer that is read")})),
    });
    if took.is_some() {
        let state = if row.is_some_and(|r| r.text("issuer") == issuer) {
            "sign-ins go on with what it said before"
        } else {
            "nobody signs in by it until it is read; a code lets people in meanwhile"
        };
        for code in UNREAD {
            let facts = failed.as_ref().filter(|(is, _)| *is == code).map(|(_, facts)| {
                let mut facts = facts.clone();
                (facts["provider"], facts["state"]) = (json!(p.name), json!(state));
                facts
            });
            told.is(code, facts);
        }
    }
    if let Some(write) = told.write("whether the provider can be used") {
        return write;
    }

    let period = v.period(provider::SYSTEM);
    let news = took.filter(|t| t.at >= due).and_then(|t| match &failed {
        None if failures == 0 && counted.is_some_and(|r| says(r, &t.said["read"])) => None,
        None => {
            let mut fields = t.said["read"].clone();
            (fields["checked_at"], fields["failures"], fields["last_error"]) = (json!(time(now.wall)), json!(0), json!(""));
            Some((fields, t.at + period, "what the provider says of itself"))
        }
        Some((code, _)) => {
            let pause = v.times().of(AGAIN_MS).saturating_mul(1 << failures.clamp(0, 16)).min(v.times().of(AGAIN_LAST_MS));
            Some((json!({"failures": failures + 1, "last_error": code}), t.at + pause, "the provider could not be read, and is asked again later"))
        }
    });
    if let Some((mut fields, next, reason)) = news {
        (fields["attempt_rev"], fields["due_ms"]) = (json!(rev), json!(next));
        return write(reason, match row {
            Some(r) => DecisionRow::Update { id: r.id, prev: r.rev, fields: object(fields) },
            None => {
                fields["provider"] = json!(p.name);
                DecisionRow::Insert { id: v.fresh(0), kind: "provider_metadata".into(), name: p.name.clone(), about: None, fields: object(fields) }
            }
        });
    }
    // A reading that changed nothing is written nowhere.
    let due = due.max(holds.map_or(0, |t| t.at + period));
    if now.running >= due {
        return Answer::Step { system: provider::SYSTEM, step, why: "what the provider says of itself is to be read".into() };
    }
    Answer::Wait { until: vec![Until::Time { at: due, clock: Clock::Running }], why: "what the provider says of itself is read again then".into() }
}

/// Whether a row has these fields already.
fn says(row: &Seen, read: &Json) -> bool {
    read.as_object().is_some_and(|all| all.iter().all(|(name, value)| row.value(name) == value))
}

/// It ends at its time, or once a gateway says that its person signed out there, or when its provider
/// is declared no longer. The gateways end it at its time by themselves; the set takes one that ended
/// before from all of them.
fn signed_in(v: &View<'_>, now: Now) -> Answer {
    let s = v.object();
    if !s.live() {
        return Answer::Nothing { why: "it has ended".into() };
    }
    // One whose end cannot be read is over.
    let ends = time_ms(s.text("ends")).unwrap_or(0);
    let issuer = s.text("issuer");
    let reason = if v.signed_out() {
        "its person signed out at a gateway"
    } else if !issuer.is_empty() && !v.all("identity_provider").iter().any(|p| p.live() && p.text("issuer") == issuer) {
        "its provider is declared no longer"
    } else if ends <= now.wall {
        "its time is over"
    } else {
        return Answer::Wait { until: vec![Until::Time { at: ends, clock: Clock::Wall }], why: "it lasts until its end, or until its person signs out".into() };
    };
    Answer::Write(Decision { reason: reason.into(), reads: vec![read(s)], rows: vec![DecisionRow::End { id: s.id, prev: s.rev }], own: Vec::new() })
}

/// A route that signs people in is not sent to a node that would serve it to anyone (R0212).
fn route(v: &View<'_>) -> Answer {
    let r = v.object();
    let gateway = Some(r).filter(|r| r.live() && r.text("who") != "public").and_then(|r| v.gateway_of(r)).and_then(|id| v.all("gateway").iter().find(|g| g.id == id));
    let facts = gateway.and_then(|g| v.node_of(g)).and_then(|on| v.all("node_facts").iter().find(|f| v.node_of(f) == Some(on)));
    let delivers = facts.is_none_or(|f| f.value("delivers").as_array().is_some_and(|all| all.iter().any(|d| d == Delivers::SignIn.word())));
    let mut told = Told::new(v);
    told.is(NO_SIGN_IN, gateway.filter(|_| !delivers).map(|g| json!({"route": r.name, "node": g.text("node"), "gateway": g.name})));
    told.write("whether its gateway's node signs people in").unwrap_or_else(|| Answer::Nothing { why: "its gateway's node can serve it, or nothing says that it cannot".into() })
}
