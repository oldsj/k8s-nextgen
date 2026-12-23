//! The controller of the domains' certificates. It issues for the cluster's own domain, from the
//! cluster's own authority (ADR 0025). Nothing issues for another yet.

use crate::cluster::SYSTEM;
use crate::own::{Own, Told, object, read};
use ng_control::{Answer, Clock, Controller, Decision, DecisionRow, Make, Now, Seen, Until, View, id_text, time_ms};
use ng_decide::certificates::{Domain, Next, Row, next};
use serde_json::json;

/// How long a certificate is good for. Its successor comes at two thirds of it.
const LIFE_MS: i64 = 30 * 86_400_000;
const NOT_ISSUED: &str = "R0402";

pub(crate) struct Certificates;

/// The secret with the key of a domain's certificate.
fn key_name(domain: &Seen) -> String {
    let name = format!("tls-{}", domain.name);
    // As long as a secret's name may be.
    if name.len() <= 63 { name } else { format!("tls-{}", id_text(domain.id)) }
}

impl Controller for Certificates {
    fn name(&self) -> &'static str {
        "certificates"
    }

    fn decide(&self, v: &View<'_>, now: Now) -> Answer {
        let d = v.object();
        let domain = d.text("domain");
        let own = Own::of(v, "certificates", key_name(d), Some(domain));
        let row = v.its("certificate").next();
        let serves = row.filter(|r| !r.text("chain").is_empty() && r.value("names")[0] == domain).map(|r| (r.int("key_version"), time_ms(r.text("renew_at")).unwrap_or(0)));
        let is = Domain { wants: d.live() && d.text("certificates") == "cluster", key: own.key, row: row.map(|_| Row { serves }) };

        let failed = own.took.and_then(|t| t.said["failed"].as_str()).map(str::to_owned);
        let why = if own.key.taken { Some(format!("{}: delete it, and a key is made", own.taken())) } else { failed };
        let served = row.map(|r| r.text("not_after")).filter(|at| !at.is_empty()).map_or("none is issued".to_owned(), |at| format!("the one that is served ends at {at}"));
        let mut told = Told::new(v);
        told.is(NOT_ISSUED, why.filter(|_| is.wants).map(|why| json!({"domain": domain, "directory": "the cluster's own authority", "error": why, "days_left": served})));
        if let Some(write) = told.write("whether its certificate is issued") {
            return write;
        }

        let write = |reason: String, rows, own_versions| {
            let reads = [Some(d), row, own.row].into_iter().flatten().map(read).collect();
            Answer::Write(Decision { reason, reads, rows, own: own_versions })
        };
        match next(&is, v.period(SYSTEM), ng_decide::certificates::Now { wall: now.wall, running: now.running }) {
            Next::Nothing => Answer::Nothing { why: format!("the certificates of {domain} are not the cluster's to issue") },
            Next::End => write(format!("{domain} has no certificate from the cluster any more"), row.map(|r| DecisionRow::End { id: r.id, prev: r.rev }).into_iter().collect(), Vec::new()),
            Next::Taken => Answer::Nothing { why: own.taken() },
            Next::MakeKey { row: new, serves } => {
                let row = || {
                    let fields = json!({"domain": d.name, "key_secret": own.name, "key_version": {"own": own.name}});
                    DecisionRow::Insert { id: v.fresh(0), kind: "certificate".into(), name: d.name.clone(), about: None, fields: object(fields) }
                };
                write(format!("a key for the next certificate of {domain}"), new.then(row).into_iter().collect(), vec![own.next(Make::SigningKey, serves)])
            }
            Next::Issue => {
                let kept = row.map(|r| r.text("chain")).unwrap_or_default();
                let step = own.step(json!({"domain": domain, "life_ms": v.times().of(LIFE_MS), "kept": kept}));
                Answer::Step { system: SYSTEM, step, why: format!("the key of {domain} is to be looked for, and certified") }
            }
            Next::Serve => {
                let mut fields = own.took.map(|t| object(t.said.clone())).unwrap_or_default();
                fields.remove("here");
                fields.extend(object(json!({"renew_by": "two-thirds", "key_secret": own.name, "key_version": own.key.newest.map(|v| v.n)})));
                write(format!("the next certificate of {domain}"), row.map(|r| DecisionRow::Update { id: r.id, prev: r.rev, fields }).into_iter().collect(), Vec::new())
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
}
