//! The controller of the domains' certificates (ADR 0025). What the cluster's own authority issues,
//! for the cluster's own domain, is here; what one outside issues is in `orders`.

use crate::cluster::SYSTEM;
use crate::orders;
use crate::own::{Own, Told, object, read};
use ng_control::{Answer, Clock, Controller, Decision, DecisionRow, Make, Now, Seen, Until, View, id_text, time_ms};
use ng_decide::certificates::{Domain, Next, Row, next};
use serde_json::json;

/// How long a certificate is good for. Its successor comes at two thirds of it.
const LIFE_MS: i64 = 30 * 86_400_000;
pub(crate) const DNS_FAILED: &str = "R0401";
pub(crate) const NOT_ISSUED: &str = "R0402";

pub(crate) struct Certificates;

/// The secret with the key of a domain's certificate.
pub(crate) fn key_name(domain: &Seen) -> String {
    let name = format!("tls-{}", domain.name);
    // As long as a secret's name may be.
    if name.len() <= 63 { name } else { format!("tls-{}", id_text(domain.id)) }
}

/// The version of the key that a row's certificate for the domain is for, and when the next is due:
/// at once where another authority is to issue it. `directory` is empty for the cluster's own.
pub(crate) fn serves(row: &Seen, domain: &str, directory: &str) -> Option<(i64, i64)> {
    let due = if row.text("directory") == directory { time_ms(row.text("renew_at")).unwrap_or(0) } else { 0 };
    (!row.text("chain").is_empty() && row.value("names")[0] == domain).then(|| (row.int("key_version"), due))
}

/// What a diagnosis says of the certificate that there is.
pub(crate) fn still_served(row: Option<&Seen>, now: Now) -> String {
    match row.map(|r| r.text("not_after")).filter(|at| !at.is_empty()) {
        None => "none is issued".into(),
        Some(at) if time_ms(at).is_some_and(|ends| ends > now.wall) => format!("the one that is served ends at {at}"),
        Some(at) => format!("the last one ended at {at}"),
    }
}

/// The next version of a certificate's key, and in the same entry the row that names it if it is `new`.
pub(crate) fn make_key(v: &View<'_>, own: &Own<'_>, row: Option<&Seen>, new: bool, serves: Option<i64>) -> Answer {
    let d = v.object();
    let row_of = || {
        let fields = json!({"domain": d.name, "key_secret": own.name, "key_version": {"own": own.name}});
        DecisionRow::Insert { id: v.fresh(0), kind: "certificate".into(), name: d.name.clone(), about: None, fields: object(fields) }
    };
    Answer::Write(Decision {
        reason: format!("a key for the next certificate of {}", d.text("domain")),
        reads: [Some(d), row, own.row].into_iter().flatten().map(read).collect(),
        rows: new.then(row_of).into_iter().collect(),
        own: vec![own.next(Make::SigningKey, serves)],
    })
}

impl Controller for Certificates {
    fn name(&self) -> &'static str {
        "certificates"
    }

    fn decide(&self, v: &View<'_>, now: Now) -> Answer {
        let d = v.object();
        // An order that is left from before is ended first, also where none is wanted now.
        let ordered = v.its("certificate").any(|r| !r.text("order").is_empty());
        if d.live() && (d.text("certificates") == "dns-challenge" || ordered) { orders::decide(v, now) } else { by_the_cluster(v, now) }
    }
}

fn by_the_cluster(v: &View<'_>, now: Now) -> Answer {
    let d = v.object();
    let domain = d.text("domain");
    let own = Own::of(v, "certificates", key_name(d), Some(domain));
    let row = v.its("certificate").next();
    let serves = row.and_then(|r| serves(r, domain, ""));
    let is = Domain { wants: d.live() && d.text("certificates") == "cluster", key: own.key, row: row.map(|_| Row { serves }) };

    let failed = own.took.and_then(|t| t.said["failed"].as_str()).map(str::to_owned);
    let why = if own.key.taken { Some(format!("{}: delete it, and a key is made", own.taken())) } else { failed };
    let mut told = Told::new(v);
    told.is(NOT_ISSUED, why.filter(|_| is.wants).map(|why| json!({"domain": domain, "directory": "the cluster's own authority", "error": why, "days_left": still_served(row, now)})));
    told.is(DNS_FAILED, None);
    if let Some(write) = told.write("whether its certificate is issued") {
        return write;
    }

    let write = |reason: String, rows| {
        let reads = [Some(d), row, own.row].into_iter().flatten().map(read).collect();
        Answer::Write(Decision { reason, reads, rows, own: Vec::new() })
    };
    match next(&is, v.period(SYSTEM), ng_decide::certificates::Now { wall: now.wall, running: now.running }) {
        Next::Nothing => Answer::Nothing { why: format!("nobody issues certificates for {domain}") },
        Next::End => write(format!("{domain} has no certificate from the cluster any more"), row.map(|r| DecisionRow::End { id: r.id, prev: r.rev }).into_iter().collect()),
        Next::Taken => Answer::Nothing { why: own.taken() },
        Next::MakeKey { row: new, serves } => make_key(v, &own, row, new, serves),
        Next::Issue => {
            let kept = row.map(|r| r.text("chain")).unwrap_or_default();
            let step = own.step(json!({"domain": domain, "life_ms": v.times().of(LIFE_MS), "kept": kept}));
            Answer::Step { system: SYSTEM, step, why: format!("the key of {domain} is to be looked for, and certified") }
        }
        Next::Serve => {
            let mut fields = own.took.map(|t| object(t.said.clone())).unwrap_or_default();
            fields.remove("here");
            // One from outside may have been in its place.
            fields.extend(object(json!({"renew_by": "two-thirds", "key_secret": own.name, "key_version": own.key.newest.map(|v| v.n), "directory": "", "account": ""})));
            write(format!("the next certificate of {domain}"), row.map(|r| DecisionRow::Update { id: r.id, prev: r.rev, fields }).into_iter().collect())
        }
        Next::Wait { wall, running } => {
            let at = |at, clock| Until::Time { at, clock };
            let until = [Some(at(wall, Clock::Wall)), running.map(|r| at(r, Clock::Running))].into_iter().flatten().collect();
            let why = match running {
                Some(_) => format!("{domain} has its certificate, until the next is due or its key is looked for"),
                None => format!("the key of {domain} was lost twice just now, and another is made then"),
            };
            Answer::Wait { until, why }
        }
    }
}
