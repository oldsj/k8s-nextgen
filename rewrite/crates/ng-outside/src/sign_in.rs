//! The controller of sign-in: the key that gateways sign their cookies with, what a gateway's node
//! says of it, the routes that wait for a node that signs people in, and the end of who signed out
//! or whose time is over (ADR 0025).

use crate::cluster::SYSTEM;
use crate::own::{Own, Told, read};
use ng_control::{Answer, Clock, Controller, Decision, DecisionRow, Make, Now, SIGN_IN_KEY, Until, View, time_ms};
use ng_decide::certificates::{KeyNow, key};
use ng_nodeproto::v1::{Delivers, GatewayPhase, Reason};
use serde_json::json;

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

/// It ends at its time, or once a gateway says that its person signed out there. The gateways end it
/// at its time by themselves; the set takes one that was signed out from the others.
fn signed_in(v: &View<'_>, now: Now) -> Answer {
    let s = v.object();
    if !s.live() {
        return Answer::Nothing { why: "it has ended".into() };
    }
    // One whose end cannot be read is over.
    let ends = time_ms(s.text("ends")).unwrap_or(0);
    let reason = if v.signed_out() {
        "its person signed out at a gateway"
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
