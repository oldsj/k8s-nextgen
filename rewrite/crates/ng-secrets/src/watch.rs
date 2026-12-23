//! Whether the value of every version that the store names is here and opens. The controller
//! `secrets` asks for a look at each secret, at the start and as often as its declaration says, and
//! opens and ends R0501 by what came of it.

use crate::{NoValue, Secrets};
use ng_admission::rev_text;
use ng_control::{Answer, Clock, Controller, Decision, DecisionRow, Now, Seen, System, Took, Until, View, id_text, parse_id, unanswered};
use ng_model::{Id, Read};
use serde_json::{Map, Value as Json, json};
use std::pin::Pin;
use std::sync::Arc;

/// The outside system by the name the declaration has for it.
const SYSTEM: &str = "secret-provider";
const CODE: &str = "R0501";

/// The controllers this crate holds.
pub fn controllers() -> Vec<Box<dyn Controller>> {
    vec![Box::new(Lost)]
}

/// The outside systems this crate speaks with.
pub fn systems(secrets: &Secrets) -> Vec<Arc<dyn System>> {
    vec![Arc::new(Provider(secrets.clone()))]
}

/// The versions a secret names whose value was not destroyed.
fn named(secret: &Seen) -> impl Iterator<Item = u64> {
    let kept = |e: &&Json| e["destroyed_at"].as_str().is_none_or(str::is_empty);
    secret.value("versions").as_array().into_iter().flatten().filter(kept).filter_map(|e| e["n"].as_u64())
}

/// Where the values are, as the runtime asks it.
struct Provider(Secrets);

impl System for Provider {
    fn name(&self) -> &'static str {
        SYSTEM
    }

    /// What is said has each version whose value is lost, and why.
    fn take(&self, secret: Id, step: Json) -> Pin<Box<dyn Future<Output = Json> + Send + '_>> {
        let folder = self.0.clone();
        Box::pin(async move {
            let Some(tenant) = step["tenant"].as_str().and_then(parse_id) else { return unanswered("the step names no tenant") };
            let versions: Vec<u64> = step["versions"].as_array().into_iter().flatten().filter_map(Json::as_u64).collect();
            let looked = tokio::task::spawn_blocking(move || versions.into_iter().filter_map(|n| Some((n.to_string(), folder.lost(tenant, secret, n)?.into()))).collect::<Map<_, _>>());
            looked.await.map_or_else(|_| unanswered("the values could not be looked at"), Json::from)
        })
    }
}

impl Secrets {
    /// Why a version has no value, if it has none.
    fn lost(&self, tenant: Id, secret: Id, version: u64) -> Option<&'static str> {
        match self.0.opens(tenant, secret, version) {
            Ok(()) => None,
            Err(NoValue::Missing) => Some("its file is not there"),
            Err(NoValue::Failed(why)) => {
                // Whoever reads the secret's tenant reads the diagnosis, and this may name a folder
                // of the control plane's machine.
                eprintln!("ngd: version {version} of the secret {} has no value (R0501): {why}", id_text(secret));
                Some("its file cannot be read, or does not open")
            }
        }
    }
}

struct Lost;

impl Controller for Lost {
    fn name(&self) -> &'static str {
        "secrets"
    }

    fn decide(&self, v: &View<'_>, now: Now) -> Answer {
        let s = v.object();
        let nothing = |why: &str| Answer::Nothing { why: why.to_owned() };
        let versions: Vec<u64> = named(s).collect();
        let row = v.its("diagnosis").find(|d| d.text("code") == CODE);
        let write = |reason: &str, row_op: DecisionRow| {
            let reads = [s].into_iter().chain(row).map(|r| Read { id: r.id, rev: r.rev }).collect();
            Answer::Write(Decision { reason: reason.to_owned(), reads, rows: vec![row_op], own: Vec::new() })
        };
        if !s.live() {
            return row.map_or_else(|| nothing("the secret is deleted"), |d| write("the secret is deleted", DecisionRow::End { id: d.id, prev: d.rev }));
        }
        let took = v.took(SYSTEM);
        // One that was not answered says nothing of the values. The next is taken after a pause.
        let answered = took.filter(|t| t.unanswered().is_none());
        let looks = |so: &str| {
            let at = answered.map(|t| t.at.saturating_add(v.period(SYSTEM))).filter(|at| *at > now.running);
            match at {
                Some(at) => Answer::Wait { until: vec![Until::Time { at, clock: Clock::Running }], why: format!("{so}, and that is looked at again") },
                None => Answer::Step { system: SYSTEM, step: json!({"tenant": id_text(s.tenant), "versions": versions}), why: format!("{so}, and that is to be looked at") },
            }
        };
        if answered.is_none() && !versions.is_empty() {
            return looks(&took.and_then(Took::unanswered).map_or("nobody has seen yet that its values are here".into(), |why| format!("whether its values are here is not known, since {why}")));
        }
        let lost: Vec<(u64, &str)> = versions.iter().filter_map(|n| Some((*n, answered?.said[n.to_string()].as_str()?))).collect();
        let open = row.filter(|d| d.text("state") == "open");
        let Some((_, error)) = lost.first() else {
            let here = "the value of every version it names is here";
            return match open {
                Some(d) => write(here, DecisionRow::Update { id: d.id, prev: d.rev, fields: object(json!({"state": "ended", "end_reason": "lifted"})) }),
                None if versions.is_empty() => nothing("it names no version that has a value"),
                None => looks(here),
            };
        };
        let versions = lost.iter().map(|(n, _)| n.to_string()).collect::<Vec<_>>().join(", ");
        let facts = json!({"secret": s.name, "versions": versions, "error": error});
        if open.is_some_and(|d| *d.value("facts") == facts) {
            return looks("its diagnosis is open");
        }
        let mut fields = object(json!({"target_rev": rev_text(s.rev), "state": "open", "facts": facts}));
        let op = match row {
            Some(d) => {
                fields.insert("end_reason".into(), Json::Null);
                DecisionRow::Update { id: d.id, prev: d.rev, fields }
            }
            None => {
                fields.extend(object(json!({"target": id_text(s.id), "code": CODE})));
                DecisionRow::Insert { id: v.fresh(0), kind: "diagnosis".into(), name: format!("{}/{}", s.name, CODE.to_lowercase()), about: None, fields }
            }
        };
        write(&format!("no value for version {versions}"), op)
    }
}

fn object(j: Json) -> Map<String, Json> {
    if let Json::Object(m) = j { m } else { Map::new() }
}
