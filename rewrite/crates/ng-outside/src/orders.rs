//! The certificate of a domain that an authority outside issues (ADR 0025), step by step. What has to
//! outlive the control plane is in the certificate's row before the step that needs it: that an
//! order is asked for, its name, and the values that it puts in the zone.

use crate::acme::SYSTEM;
use crate::certificates::{DNS_FAILED, NOT_ISSUED, key_name, make_key, serves, still_served};
use crate::cluster;
use crate::dns::setup;
use crate::own::{Own, Told, hex, object, read, still};
use ng_control::{Answer, Clock, Decision, DecisionRow, Make, Now, Seen, Took, Until, View, id_text, rev_text, time, time_ms};
use ng_crypto::sha256;
use ng_decide::certificates::{Advice, Go, Order, Outside, Row, Tried, outside, renewal};
use serde_json::{Value as Json, json};

/// What `order` has in a row from when one is asked for until its name is known.
const ASKED: &str = "new";
const DAY_MS: i64 = 86_400_000;
/// A step goes on for this long by itself, which is less than the runtime gives it.
const WITHIN_MS: i64 = 45_000;

/// The secret with the key of the cluster's account at an authority. Another authority is given
/// another key.
fn account_name(directory: &str) -> String {
    format!("acme-account-{}", hex(&sha256(directory.as_bytes())[..16]))
}

/// An order as the row has it: its name, the domain that it is for, and what it put in the zone.
struct Named<'a> {
    url: &'a str,
    domain: &'a str,
    values: Vec<&'a str>,
}

fn named(order: &str) -> Option<Named<'_>> {
    let mut parts = order.split(' ');
    let (url, domain) = parts.next().zip(parts.next())?;
    Some(Named { url, domain, values: parts.collect() })
}

/// The last step, if it was of this kind and something was said.
fn did<'t>(took: Option<&'t Took>, what: &str) -> Option<&'t Took> {
    took.filter(|t| t.step["do"] == what && t.unanswered().is_none())
}

/// Why the last step came to nothing, if it was of one of these kinds.
fn why(took: Option<&Took>, of: [&str; 2]) -> Option<String> {
    let t = took.filter(|t| of.iter().any(|what| t.step["do"] == *what))?;
    ["failed", "over", "unanswered"].iter().find_map(|k| t.said[*k].as_str()).map(str::to_owned)
}

pub(crate) fn decide(v: &View<'_>, now: Now) -> Answer {
    let d = v.object();
    let (domain, directory) = (d.text("domain"), d.text("directory"));
    let wants = d.text("certificates") == "dns-challenge";
    let own = Own::of(v, "certificates", key_name(d), None);
    let account = Own::of(v, "certificates", account_name(directory), None);
    let row = v.its("certificate").next();
    let field = |f: &str| row.map(|r| r.text(f)).unwrap_or_default();
    let setup = setup(v, d, "certificates");
    let took = v.took(SYSTEM);

    let checked = setup.as_ref().ok().map(|s| hex(&sha256(json!([domain, s]).to_string().as_bytes())));
    let tried = match (&checked, &setup) {
        (Some(is), _) if field("checked") == is => Tried::Known,
        (_, Ok(s)) if did(took, "try").is_some_and(|t| t.step["domain"] == domain && t.step["setup"] == *s && t.said["works"] == true) => Tried::Works,
        _ => Tried::No,
    };
    let newest = own.key.newest.map(|k| k.n);
    let served = row.and_then(|r| serves(r, domain, directory));
    let is_served = served.is_some_and(|(n, _)| Some(n) == newest);
    let open = named(field("order"));
    let order = match (field("order"), &open) {
        ("", _) => Order::None,
        (_, Some(o)) => {
            // Nothing of it can be in the zone, or nothing can take it away.
            let away = o.values.is_empty() || (!wants && setup.is_err());
            let still = o.domain == domain && field("directory") == directory;
            opened(o, took.filter(|t| t.step["order"] == o.url), wants, still, away, newest)
        }
        (_, None) => match did(took, "order").filter(|t| row.is_some_and(|r| t.step["of"] == rev_text(r.rev))) {
            Some(t) if t.said["url"].is_string() => Order::Made,
            Some(_) => Order::Failed,
            // Whoever asked for it is gone, or was not heard in time.
            None if took.is_some_and(|t| row.is_some_and(|r| t.step["of"] == rev_text(r.rev))) => Order::Failed,
            None if row.and_then(|r| v.written(r.index)).is_none_or(|w| w.running < v.started()) => Order::Failed,
            None => Order::Asked,
        },
    };

    // ---- What is wrong, first: the step after a failure takes its place.
    let certificate = still_served(row, now);
    let not_issued = if own.key.taken || (account.key.taken && !is_served) {
        Some(format!("{}: delete it, and a key is made", if own.key.taken { own.taken() } else { account.taken() }))
    } else if is_served {
        None
    } else {
        why(took, ["order", "go on"]).or_else(|| still(v, NOT_ISSUED))
    };
    let dns_failed = match &setup {
        Err(why) => Some(why.clone()),
        Ok(_) => match why(took, ["try", "clear"]) {
            None if tried == Tried::No || open.is_some() => still(v, DNS_FAILED),
            why => why,
        },
    };
    let method = if d.text("certificates_dns").is_empty() { d.text("dns") } else { d.text("certificates_dns") };
    let mut told = Told::new(v);
    told.is(NOT_ISSUED, not_issued.filter(|_| wants).map(|why| json!({"domain": domain, "directory": directory, "error": why, "days_left": certificate})));
    told.is(DNS_FAILED, dns_failed.filter(|_| wants).map(|why| json!({"domain": domain, "method": method, "error": why, "days_left": certificate})));
    if let Some(write) = told.write("whether its certificate is issued") {
        return write;
    }
    let setup = match setup {
        Ok(setup) => setup,
        Err(why) if wants => return Answer::Nothing { why: format!("no certificate can be asked for: {why}") },
        Err(_) => Json::Null,
    };

    // ---- The next step.
    let begun = if is_served { Vec::new() } else { row.map(|r| begun(v, r, now)).unwrap_or_default() };
    let advice = did(took, "advise").filter(|t| t.step["chain"] == field("chain")).map_or(Advice::Ask, |t| match t.at.saturating_add(v.period(SYSTEM)) {
        until if until <= now.running => Advice::Ask,
        _ if row.and_then(|r| due(v, r, t)).is_some() => Advice::New,
        until => Advice::Until(until),
    });
    let has = if account.key.taken { Some(true) } else { account.key.newest.map(|_| false) };
    let is = Outside { wants, key: own.key, account: has, tried, row: row.map(|_| Row { serves: served }), order, begun: &begun, advice };

    let write = |reason: String, fields: Json, own_versions: Vec<ng_control::Own>| {
        let reads = [Some(d), row, own.row, account.row].into_iter().flatten().map(read).collect();
        let rows = row.filter(|_| !fields.is_null()).map(|r| DecisionRow::Update { id: r.id, prev: r.rev, fields: object(fields) }).into_iter().collect();
        Answer::Write(Decision { reason, reads, rows, own: own_versions })
    };
    let step = |what: &str, more: Json, why: String| {
        let mut step = object(more);
        step.extend(object(json!({"do": what, "domain": domain})));
        Answer::Step { system: SYSTEM, step: Json::Object(step), why }
    };
    let within = v.times().of(WITHIN_MS);
    // What a step needs to speak as the account that an order is of.
    let at = json!({"directory": directory, "root": d.text("directory_root"), "account": account.step(json!({})), "url": field("account")});
    let with = |more: Json| {
        let mut all = object(at.clone());
        all.extend(object(more));
        Json::Object(all)
    };
    let (url, values) = open.as_ref().map(|o| (o.url, o.values.clone())).unwrap_or_default();
    let said = took.map(|t| &t.said).unwrap_or(&Json::Null);

    match outside(&is, v.period(cluster::SYSTEM), |ms| v.times().of(ms), ng_decide::certificates::Now { wall: now.wall, running: now.running }) {
        Go::Nothing => Answer::Nothing { why: format!("no authority outside is asked for {domain}") },
        Go::MakeKey { row: new, serves } => make_key(v, &own, row, new, serves),
        Go::MakeAccount => write(format!("a key for the cluster's account at {directory}"), Json::Null, vec![account.next(Make::SigningKey, None)]),
        Go::Taken => Answer::Nothing { why: if own.key.taken { own.taken() } else { account.taken() } },
        Go::Look => Answer::Step { system: cluster::SYSTEM, step: own.step(json!({})), why: format!("the key of {domain} is to be looked for") },
        Go::Try => {
            let value = format!("nextgen-check-{}", id_text(d.id));
            step("try", json!({"setup": setup, "value": value, "within_ms": within}), format!("a TXT record is to be written at _acme-challenge.{domain}, seen and removed"))
        }
        Go::Works => write(format!("the TXT records of {domain} can be written"), json!({ "checked": checked }), Vec::new()),
        Go::Begin => {
            let mut fields = json!({"order": ASKED, "directory": directory, "account": ""});
            // Advice is of a certificate that this authority issued.
            if field("directory") != directory {
                fields["renew_by"] = json!("two-thirds");
            }
            write(format!("an order for {domain} is asked for at {directory}"), fields, Vec::new())
        }
        Go::Ask => {
            // An authority can refuse an order for what it says it replaces, so only the first one says it.
            let first = row.is_some_and(|r| r.text("renew_by") == "ari" && issued(v, r).is_some_and(|(_, at)| begun.iter().filter(|b| **b > at).count() == 1));
            let more = json!({"of": row.map(|r| rev_text(r.rev)), "contact": d.text("contact"), "replaces": first.then(|| field("chain"))});
            step("order", with(more), format!("{directory} is to be asked for an order for {domain}"))
        }
        Go::Name => {
            let order = format!("{} {domain}", said["url"].as_str().unwrap_or_default());
            write(format!("the order for {domain} is made"), json!({"order": order, "account": said["account"]}), Vec::new())
        }
        Go::GoOn => {
            let more = json!({"order": url, "key": own.step(json!({})), "setup": setup, "values": values, "within_ms": within});
            step("go on", with(more), format!("the order for {domain} goes on"))
        }
        Go::Values => {
            let all: Vec<&str> = [url, domain].into_iter().chain(said["values"].as_array().into_iter().flatten().filter_map(Json::as_str)).collect();
            write(format!("what the order for {domain} is to put in the zone"), json!({ "order": all.join(" ") }), Vec::new())
        }
        Go::Serve => {
            let mut fields = said["issued"].clone();
            let ends = time_ms(fields["not_after"].as_str().unwrap_or_default()).unwrap_or(0);
            fields["renew_at"] = json!(time(renewal(now.wall, ends, None, 0).0));
            fields["renew_by"] = json!("two-thirds");
            fields["key_secret"] = json!(own.name);
            fields["key_version"] = json!(newest);
            write(format!("the next certificate of {domain}"), fields, Vec::new())
        }
        Go::Clear => {
            let of = open.as_ref().map(|o| o.domain).unwrap_or_default();
            let why = format!("what the order for {of} put in the zone is to be removed");
            // The domain can have another name by now.
            Answer::Step { system: SYSTEM, step: json!({"do": "clear", "domain": of, "order": url, "setup": setup, "values": values}), why }
        }
        Go::Close => {
            let lost = order == Order::Failed && said["lost"] == true;
            let left = !values.is_empty() && did(took, "clear").is_none_or(|t| t.said["cleared"] != true);
            let reason = if order == Order::Failed {
                format!("no order was made for {domain}")
            } else if left {
                format!("the order for {domain} is over, and its TXT values may still be in the zone, since they could not be removed")
            } else {
                format!("the order for {domain} is over")
            };
            write(reason, json!({"order": ""}), if lost { vec![account.next(Make::SigningKey, None)] } else { Vec::new() })
        }
        Go::Advise => step("advise", with(json!({"chain": field("chain")})), format!("{directory} is to be asked when the certificate of {domain} is renewed")),
        Go::Advised => {
            let fields = row.zip(took).and_then(|(r, t)| due(v, r, t)).unwrap_or_default();
            write(format!("when the certificate of {domain} is renewed"), fields, Vec::new())
        }
        Go::Wait { wall, running } => {
            // A certificate that ends is told of just then, and so one of another domain can take its place.
            let ends = time_ms(field("not_after")).filter(|at| *at > now.wall);
            let until = [wall.map(|at| Until::Time { at, clock: Clock::Wall }), ends.map(|at| Until::Time { at, clock: Clock::Wall }), running.map(|at| Until::Time { at, clock: Clock::Running })];
            let why = match (is_served, running) {
                (true, _) => format!("{domain} has its certificate, until the next is due, its key is looked for or its authority is asked for advice"),
                (false, Some(_)) => format!("the last order for {domain} came to nothing, and the next waits: each counts against a limit of {directory}"),
                (false, None) => format!("the key of {domain} was lost twice just now, and another is made then"),
            };
            Answer::Wait { until: until.into_iter().flatten().collect(), why }
        }
    }
}

/// What came of the last step with an order that has a name. `took` is of this order.
fn opened(o: &Named<'_>, took: Option<&Took>, wants: bool, still: bool, away: bool, newest: Option<i64>) -> Order {
    if let Some(t) = took.filter(|t| t.step["do"] == "clear") {
        // Where no certificate is wanted, the zone may be gone with its credential: one try is all.
        return if t.said["cleared"] == true || !wants { Order::Away } else { Order::Over };
    }
    let over = if away { Order::Away } else { Order::Over };
    if !still || !wants {
        return over;
    }
    let Some(t) = did(took, "go on") else { return Order::Open };
    if t.said["issued"].is_object() {
        // A key that was lost since is no use.
        return if t.step["key"]["version"].as_i64() == newest { Order::Issued } else { over };
    }
    let unknown = |v: &Json| v.as_str().is_some_and(|v| !o.values.contains(&v));
    match (&t.said["values"], &t.said["over"]) {
        (Json::Array(all), _) if all.iter().any(unknown) => Order::Needs,
        (_, Json::String(_)) => over,
        _ => Order::Open,
    }
}

/// When orders were asked for in the last day, the newest first.
fn begun(v: &View<'_>, row: &Seen, now: Now) -> Vec<i64> {
    let since = now.running.saturating_sub(v.times().of(DAY_MS));
    let mut out = Vec::new();
    v.history(row, |r| {
        let Some(at) = v.written(r.index).map(|w| w.running).filter(|at| *at > since) else { return false };
        if r.text("order") == ASKED {
            out.push(at);
        }
        true
    });
    out
}

/// When the certificate in the row came into it, on the wall clock and on the running one.
fn issued(v: &View<'_>, row: &Seen) -> Option<(i64, i64)> {
    let mut at = row.index;
    v.history(row, |r| {
        let same = r.text("chain") == row.text("chain");
        if same {
            at = r.index;
        }
        same
    });
    v.written(at).map(|w| (w.wall, w.running))
}

/// When its certificate is renewed by what the authority said, if the row has something else.
fn due(v: &View<'_>, row: &Seen, advised: &Took) -> Option<Json> {
    let window = advised.said["window"][0].as_i64().zip(advised.said["window"][1].as_i64());
    if !advised.said["failed"].is_null() || (window.is_none() && row.text("renew_by") != "ari") {
        return None;
    }
    let part = sha256(row.text("serial").as_bytes());
    let from = issued(v, row).map_or(0, |(wall, _)| wall);
    let (at, by_advice) = renewal(from, time_ms(row.text("not_after")).unwrap_or(0), window, u16::from_be_bytes([part[0], part[1]]));
    let (at, by) = (time(at), if by_advice { "ari" } else { "two-thirds" });
    (row.text("renew_at") != at || row.text("renew_by") != by).then(|| json!({"renew_at": at, "renew_by": by}))
}
