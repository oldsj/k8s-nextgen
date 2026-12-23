//! Whether the value of every version that the store names is here and opens. A task looks, at the
//! start and as often as the declaration of the controller `secrets` says, and tells the runtime;
//! the controller answers from what was told, and opens and ends R0501.

use crate::{NoValue, Secrets};
use ng_admission::rev_text;
use ng_control::{Answer, Control, Controller, Decision, DecisionRow, Now, Seen, View, id_text};
use ng_model::Read;
use serde_json::{Map, Value as Json, json};
use std::collections::BTreeMap;
use std::time::Duration;

/// The outside system by the name the declaration has for it.
const SYSTEM: &str = "secret-provider";
const CODE: &str = "R0501";

/// The controllers this crate holds.
pub fn controllers() -> Vec<Box<dyn Controller>> {
    vec![Box::new(Lost)]
}

/// The versions a secret names whose value was not destroyed.
fn named(secret: &Seen) -> impl Iterator<Item = u64> {
    let kept = |e: &&Json| e["destroyed_at"].as_str().is_none_or(str::is_empty);
    secret.value("versions").as_array().into_iter().flatten().filter(kept).filter_map(|e| e["n"].as_u64())
}

impl Secrets {
    /// Looks for as long as the process runs.
    pub async fn watch(self, control: Control) {
        loop {
            let done = match self.look(&control).await {
                Ok(()) => control.check_every(SYSTEM).await,
                Err(why) => Err(why),
            };
            let next = done.unwrap_or_else(|why| {
                eprintln!("ngd: whether the secrets' values are here was not looked at, and is in a minute: {why}");
                Duration::from_secs(60)
            });
            tokio::time::sleep(next).await;
        }
    }

    async fn look(&self, control: &Control) -> Result<(), String> {
        let all = control.read(|look| look.every("secret")).await?;
        let folder = self.clone();
        let opened = tokio::task::spawn_blocking(move || all.into_iter().map(|s| (s.id, folder.lost(&s))).collect::<Vec<_>>());
        for (id, mut lost) in opened.await.map_err(|e| e.to_string())? {
            if !lost.is_empty() {
                // One that was destroyed since it was read is gone by right.
                let now = control.read(|look| look.object(id)).await?.filter(Seen::live);
                lost.retain(|n, _| now.as_ref().is_some_and(|s| named(s).any(|m| m == *n)));
            }
            let said: Map<String, Json> = lost.into_iter().map(|(n, why)| (n.to_string(), why.into())).collect();
            control.checked(SYSTEM, id, said.into());
        }
        Ok(())
    }

    fn lost(&self, secret: &Seen) -> BTreeMap<u64, String> {
        let why = |n| match self.0.opens(secret.tenant, secret.id, n) {
            Ok(()) => None,
            Err(NoValue::Missing) => Some((n, "its file is not there".to_owned())),
            Err(NoValue::Failed(why)) => {
                // Whoever reads the secret's tenant reads the diagnosis, and this may name a folder
                // of the control plane's machine.
                eprintln!("ngd: version {n} of the secret {} has no value (R0501): {why}", id_text(secret.id));
                Some((n, "its file cannot be read, or does not open".to_owned()))
            }
        };
        named(secret).filter_map(why).collect()
    }
}

struct Lost;

impl Controller for Lost {
    fn name(&self) -> &'static str {
        "secrets"
    }

    fn decide(&self, v: &View<'_>, _: Now) -> Answer {
        let s = v.object();
        let nothing = |why: &str| Answer::Nothing { why: why.to_owned() };
        let row = v.its("diagnosis").find(|d| d.text("code") == CODE);
        let write = |reason: &str, row_op: DecisionRow| {
            let reads = [s].into_iter().chain(row).map(|r| Read { id: r.id, rev: r.rev }).collect();
            Answer::Write(Decision { reason: reason.to_owned(), reads, rows: vec![row_op] })
        };
        if !s.live() {
            return row.map_or_else(|| nothing("the secret is deleted"), |d| write("the secret is deleted", DecisionRow::End { id: d.id, prev: d.rev }));
        }
        let Some(said) = v.checked(SYSTEM) else { return nothing("whether its values are here was not looked at yet") };
        let lost: Vec<(u64, &str)> = named(s).filter_map(|n| Some((n, said[n.to_string()].as_str()?))).collect();
        let open = row.filter(|d| d.text("state") == "open");
        let Some((_, error)) = lost.first() else {
            let ends = |d: &Seen| write("the value of every version it names is here", DecisionRow::Update { id: d.id, prev: d.rev, fields: object(json!({"state": "ended", "end_reason": "lifted"})) });
            return open.map_or_else(|| nothing("the value of every version it names is here"), ends);
        };
        let versions = lost.iter().map(|(n, _)| n.to_string()).collect::<Vec<_>>().join(", ");
        let facts = json!({"secret": s.name, "versions": versions, "error": error});
        if open.is_some_and(|d| *d.value("facts") == facts) {
            return nothing("its diagnosis is open");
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
