//! The controller of DNS records (ADR 0025). For each host of a route, and each host that a gateway
//! signs people in at, under a domain with `records: dns`, the zone has the gateway's address. It
//! acts on the domain, whose zone is asked once for all of its hosts; a route and a gateway say only
//! what was found at their own.

use crate::dns::{SYSTEM, TTL, setup, zone_of};
use crate::own::{Told, hex, object, read, still};
use ng_control::{Answer, Clock, Controller, Decision, DecisionRow, Now, Seen, Took, Until, View, id_text};
use ng_crypto::sha256;
use ng_decide::records::{Hosts, next};
use serde_json::{Map, Value as Json, json};
use std::collections::{BTreeMap, BTreeSet};
use std::net::IpAddr;

const ZONE_FAILED: &str = "R0410";
const ROUTE_FOREIGN: &str = "R0213";
const SIGN_IN_FOREIGN: &str = "R0703";
/// Rows that one decision writes. It makes no more identities than 256.
const ROWS: usize = 200;
/// A step goes on for this long by itself, which is less than the runtime gives it.
const WITHIN_MS: i64 = 45_000;
/// From the end of one step to the next for a domain whose hosts somebody made others by then. Anyone
/// who makes routes can, and each step asks for the zone again. One that goes on with what the last
/// found waits for nothing ([`goes_on`]).
const APART_MS: i64 = 5_000;

pub(crate) struct Records;

impl Controller for Records {
    fn name(&self) -> &'static str {
        "records"
    }

    fn decide(&self, v: &View<'_>, now: Now) -> Answer {
        let o = v.object();
        match o.kind.as_str() {
            "domain" => domain(v, now),
            "route" => found(v, now, ROUTE_FOREIGN, o.text("host"), v.gateway_of(o).and_then(|id| address(v, id))),
            "gateway" => found(v, now, SIGN_IN_FOREIGN, o.text("sign_in_host"), Some(o.text("address"))),
            _ => Answer::Nothing { why: "nothing is done for it".into() },
        }
    }
}

fn address<'v>(v: &'v View<'_>, gateway: ng_model::Id) -> Option<&'v str> {
    v.all("gateway").iter().find(|g| g.id == gateway).map(|g| g.text("address"))
}

/// The declared domain that a host is under, the longest.
fn covering<'v>(v: &'v View<'_>, host: &str) -> Option<&'v Seen> {
    let under = |d: &&Seen| d.live() && host.strip_suffix(d.text("domain")).is_some_and(|before| before.is_empty() || before.ends_with('.'));
    v.all("domain").iter().filter(under).max_by_key(|d| d.text("domain").len())
}

/// Every host that something is served at, with what that is and the address it leads to.
fn hosts<'v>(v: &'v View<'_>, of: impl Fn(&str) -> bool) -> BTreeMap<&'v str, (&'v str, String)> {
    let routes = v.all("route").iter().filter(|r| r.live() && of(r.text("host")));
    let routes = routes.filter_map(|r| Some((r.text("host"), (address(v, v.gateway_of(r)?)?, format!("route {}", r.name)))));
    let gateways = v.all("gateway").iter().filter(|g| g.live() && !g.text("sign_in_host").is_empty() && of(g.text("sign_in_host")));
    routes.chain(gateways.map(|g| (g.text("sign_in_host"), (g.text("address"), format!("gateway {}", g.name))))).collect()
}

fn domain(v: &View<'_>, now: Now) -> Answer {
    let d = v.object();
    let rows: BTreeMap<&str, &Seen> = v.its("dns_record").filter(|r| r.live()).map(|r| (r.text("host"), r)).collect();
    let wants = d.live() && d.text("records") == "dns";
    let (setup, took) = (setup(v, d, "records"), v.took(SYSTEM));
    let failed = match (&setup, took) {
        (Err(why), _) => wants.then(|| why.clone()),
        (Ok(_), Some(t)) => ["failed", "unanswered"].iter().find_map(|k| t.said[*k].as_str()).map(str::to_owned),
        (Ok(_), None) => still(v, ZONE_FAILED),
    };
    let method = if d.text("records_dns").is_empty() { d.text("dns") } else { d.text("records_dns") };
    let mut told = Told::new(v);
    told.is(ZONE_FAILED, failed.filter(|_| wants || !rows.is_empty()).map(|why| json!({"domain": d.text("domain"), "method": method, "error": why})));
    if let Some(write) = told.write("whether its records can be written") {
        return write;
    }
    if !wants && rows.is_empty() {
        return Answer::Nothing { why: "the cluster writes no DNS records for it".into() };
    }
    let end = |r: &Seen| DecisionRow::End { id: r.id, prev: r.rev };
    let write = |reason: String, rows: Vec<DecisionRow>, of: Vec<&Seen>| Answer::Write(Decision { reason, reads: [d].into_iter().chain(of).map(read).collect(), rows, own: Vec::new() });
    let setup = match setup {
        Ok(setup) if d.live() => setup,
        Err(why) if wants => return Answer::Nothing { why: format!("no record can be written: {why}") },
        Ok(_) | Err(_) => {
            let left: Vec<&Seen> = rows.values().copied().take(ROWS).collect();
            return write(format!("nothing can remove the records of {} any more, and they stay in the zone", d.text("domain")), left.iter().map(|r| end(r)).collect(), left);
        }
    };

    let zone = zone_of(d);
    let is_its = |host: &str| wants && covering(v, host).is_some_and(|c| c.id == d.id);
    // A record in another zone, from before `zone` was changed, goes before the new one comes.
    let stays = |host: &str| rows.get(host).is_none_or(|r| r.text("zone") == zone);
    let all = hosts(v, |host| is_its(host) && stays(host));
    let passes = |r: &Seen| {
        let other = covering(v, r.text("host")).filter(|c| c.id != d.id && c.text("records") == "dns" && zone_of(c) == r.text("zone"));
        other.is_some() && hosts(v, |host| host == r.text("host")).len() == 1
    };
    let said = |what: &str| took.and_then(|t| t.said[what].as_array()).into_iter().flatten().filter_map(Json::as_str);
    // What was found for another address than the one that is wanted now says nothing.
    let same = |host: &&str| took.is_some_and(|t| ["look", "keep"].iter().any(|of| t.step[*of][*host].as_str().is_some_and(|a| all.get(host).is_some_and(|(to, _)| *to == a))));
    let is = Hosts {
        wanted: all.iter().map(|(host, (to, what))| (*host, (*to, what.as_str()))).collect(),
        rows: rows.iter().map(|(host, r)| (*host, (r.text("value"), r.text("for")))).collect(),
        free: said("free").filter(same).collect(),
        gone: said("gone").collect(),
        passed: rows.iter().filter(|(host, r)| !all.contains_key(*host) && passes(r)).map(|(host, _)| *host).collect::<BTreeSet<_>>(),
    };
    let n = next(&is);
    if n.writes() {
        let fields = |host: &str| {
            let (to, what) = is.wanted.get(host).copied().unwrap_or_default();
            let kind = if to.parse::<IpAddr>().is_ok_and(|ip| ip.is_ipv6()) { "AAAA" } else { "A" };
            object(json!({"domain": d.name, "host": host, "type": kind, "value": to, "ttl": TTL, "zone": zone, "for": what, "status": "kept"}))
        };
        let insert = n.insert.iter().enumerate().take(ROWS).map(|(i, host)| DecisionRow::Insert { id: v.fresh(u8::try_from(i).unwrap_or(u8::MAX)), kind: "dns_record".into(), name: row_name(d, host), about: None, fields: fields(host) });
        let update = n.update.iter().filter_map(|host| rows.get(host).map(|r| DecisionRow::Update { id: r.id, prev: r.rev, fields: fields(host) }));
        let ends = n.end.iter().filter_map(|host| rows.get(host)).map(|r| end(r));
        let changed: Vec<DecisionRow> = insert.chain(update).chain(ends).take(ROWS).collect();
        let of = n.update.iter().chain(&n.end).filter_map(|host| rows.get(host).copied()).take(ROWS).collect();
        return write(format!("the DNS records of {}, before they are written and after they are gone", d.text("domain")), changed, of);
    }

    let to = |hosts: &[&str]| hosts.iter().map(|host| ((*host).to_owned(), json!(is.wanted.get(host).map(|(to, _)| to)))).collect::<Map<_, _>>();
    let clear: Map<String, Json> = n.clear.iter().map(|host| ((*host).to_owned(), json!(rows.get(host).map(|r| r.text("zone"))))).collect();
    let step = json!({"setup": setup, "cluster": id_text(d.tenant), "look": to(&n.look), "keep": to(&n.keep), "clear": clear, "within_ms": v.times().of(WITHIN_MS)});
    // The runtime keeps two steps apart that are the same.
    if let Some(at) = took.filter(|t| t.step != step && !goes_on(&t.step, &step)).map(|t| t.at.saturating_add(v.times().of(APART_MS))).filter(|at| *at > now.running) {
        return Answer::Wait { until: vec![Until::Time { at, clock: Clock::Running }], why: format!("the hosts of {} are others than when its zone was asked just now, and it is asked again in a moment", d.text("domain")) };
    }
    let good = took.filter(|t| t.step == step && t.said["free"].is_array() && t.said["failed"].is_null());
    checked(v, now, good, step, format!("the names of {} hold what they are to hold", d.text("domain")))
}

/// Whether a step has what the last one had, and differs only by what came of it: a host that was looked
/// at has its row and is kept, and one that was cleared is gone. A route that somebody made, moved or
/// deleted is more than that.
fn goes_on(last: &Json, step: &Json) -> bool {
    let has = |step: &Json, of: &[&str], host: &String, v: &Json| of.iter().any(|of| step[*of].get(host) == Some(v));
    let all_in = |a: &Json, b: &Json, of: &[&str]| of.iter().filter_map(|part| a[*part].as_object()).flatten().all(|(host, v)| has(b, of, host, v));
    let served = ["look", "keep"];
    last["setup"] == step["setup"] && all_in(step, last, &served) && all_in(last, step, &served) && all_in(step, last, &["clear"])
}

/// Waits until a check is due again, or asks for one.
fn checked(v: &View<'_>, now: Now, good: Option<&Took>, step: Json, why: String) -> Answer {
    match good.map(|t| t.at.saturating_add(v.period(SYSTEM))).filter(|at| *at > now.running) {
        Some(at) => Answer::Wait { until: vec![Until::Time { at, clock: Clock::Running }], why },
        None => Answer::Step { system: SYSTEM, step, why: "what its name holds is to be looked at".into() },
    }
}

/// One of a domain's records. Two domains can have one for the same host, while it passes from one to
/// the other.
fn row_name(d: &Seen, host: &str) -> String {
    let name = format!("{}/{host}", d.name);
    if name.len() <= 253 { name } else { format!("{}/{}", d.name, hex(&sha256(host.as_bytes()))) }
}

/// What a route or a gateway says of its own host.
fn found(v: &View<'_>, now: Now, code: &str, host: &str, address: Option<&str>) -> Answer {
    let o = v.object();
    let d = Some(host).filter(|h| o.live() && !h.is_empty()).and_then(|h| covering(v, h)).filter(|d| d.text("records") == "dns");
    let Some((d, want)) = d.zip(address) else {
        let mut told = Told::new(v);
        told.is(code, None);
        return told.write("no record is written for it").unwrap_or_else(|| Answer::Nothing { why: "the cluster writes no DNS record for it".into() });
    };
    let step = json!({"domain": id_text(d.id), "host": host, "want": want});
    let known = v.took(SYSTEM).filter(|t| t.step == step && t.unanswered().is_none() && t.said["unknown"].is_null());
    if let Some(t) = known {
        let kind = if want.contains(':') { "AAAA" } else { "A" };
        let mut told = Told::new(v);
        told.is(code, t.said["foreign"].as_str().map(|holds| json!({"host": host, "holds": holds, "want": format!("{kind} {want}"), "domain": d.name})));
        if let Some(write) = told.write("what its DNS name holds") {
            return write;
        }
    }
    checked(v, now, known, step, "what its name holds is looked at again".into())
}

#[cfg(test)]
mod tests {
    use super::goes_on;
    use serde_json::json;

    /// Each step reads the zone, so whoever makes and deletes routes must not have one step after another.
    #[test]
    fn only_what_the_last_step_found_goes_on_at_once() {
        let step = |look, keep, clear| json!({"setup": {"zone": "z"}, "look": look, "keep": keep, "clear": clear});
        let last = step(json!({"a": "1"}), json!({"b": "1"}), json!({"c": "z"}));
        assert!(goes_on(&last, &step(json!({}), json!({"a": "1", "b": "1"}), json!({}))), "a has its row, and c is gone");
        for (what, next) in [
            ("a new host", step(json!({"a": "1", "d": "1"}), json!({"b": "1"}), json!({}))),
            ("another address", step(json!({}), json!({"a": "1", "b": "2"}), json!({}))),
            ("a route that was deleted, with a row", step(json!({}), json!({"a": "1"}), json!({"b": "z"}))),
            ("and with none", step(json!({}), json!({"b": "1"}), json!({}))),
        ] {
            assert!(!goes_on(&last, &next), "{what}");
        }
        let mut other = last.clone();
        other["setup"]["zone"] = json!("y");
        assert!(!goes_on(&last, &other));
    }
}
