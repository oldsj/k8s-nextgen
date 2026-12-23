//! controller:diagnoses: what `ng_decide::diagnoses` is given, and the rows of what it answers. A
//! workload has one row for each code, which opens and ends; its history has each time.

use crate::{Answer, Controller, Decision, DecisionRow, Now, Seen, View, id_text};
use ng_decide::diagnoses::{self, Answer as Decided, Ended, Open, Seen as Said};
use ng_nodeproto::v1::{Phase, Readiness, Reason};
use ng_model::Read;
use serde_json::{Map, Value as Json, json};

pub(crate) struct Diagnoses;

/// What the instance's node says of the current generation.
fn said(v: &View<'_>, i: &Seen) -> Option<Said> {
    let (_, heard) = v.heard(i.text("node"))?;
    let mut current = heard.report.executions.iter().filter(|e| e.instance == i.id && i64::try_from(e.generation) == Ok(i.int("generation")));
    Some(current.next_back().map_or(Said::NotReady, |e| match &e.phase {
        Phase::Running { readiness: Readiness::Ready { .. }, .. } => Said::Ready,
        Phase::Failed(fault) => match fault.reason {
            Reason::ImageNotFound | Reason::ImageAuth | Reason::ImageUnreachable | Reason::ImageDigest { .. } | Reason::ImageForm { .. } => {
                let detail = fault.detail.as_ref().map(ToString::to_string).unwrap_or_default();
                Said::NoImage { error: format!("{:?} {detail}", fault.reason).trim_end().to_owned() }
            }
            Reason::NoRoom { .. }
            | Reason::UserRange { .. }
            | Reason::UserUnknown
            | Reason::VolumeMissing { .. }
            | Reason::VolumeForeign { .. }
            | Reason::SecretMissing { .. }
            | Reason::FileDigest { .. }
            | Reason::PathToPeer { .. }
            | Reason::Tool { .. }
            | Reason::Internal => Said::NotReady,
        },
        Phase::Running { readiness: Readiness::NotReady { .. }, .. } | Phase::Fetching | Phase::Starting | Phase::Stopping | Phase::Ended => Said::NotReady,
    }))
}

fn ended(i: &Seen) -> Option<Ended> {
    let end = i.value("last_end");
    let number = |name: &str| end[name].as_str().and_then(|s| s.parse::<i64>().ok());
    (i.text("state") == "backoff").then(|| Ended {
        code: number("code").or_else(|| number("signal").map(|s| 128 + s)),
        ran_ms: number("ran_ms").unwrap_or(0),
        was_ready: end["was_ready"] == "true",
    })
}

impl Controller for Diagnoses {
    fn name(&self) -> &'static str {
        "diagnoses"
    }

    fn decide(&self, v: &View<'_>, _: Now) -> Answer {
        let w = v.object;
        let (i, p) = (v.its("instance").next(), v.its("placement").next());
        let open = v.its("diagnosis").find(|d| d.text("state") == "open");
        let answer = diagnoses::decide(&diagnoses::View {
            name: w.name.clone(),
            live: w.live(),
            image: w.text("image").to_owned(),
            runs_rev: p.map(|p| p.text("workload_rev").to_owned()),
            open: open.map(|d| Open { code: d.text("code").to_owned(), rev: d.text("target_rev").to_owned() }),
            ended: i.and_then(ended),
            seen: i.and_then(|i| said(v, i)),
        });
        let (rows, reason) = match answer {
            Decided::Nothing(why) => return Answer::Nothing { why },
            Decided::Open { code, facts, why } => {
                let Some((i, p)) = i.zip(p) else { return Answer::Nothing { why } };
                let mut fields = Map::new();
                fields.insert("target_rev".into(), p.value("workload_rev").clone());
                fields.insert("generation".into(), i.value("generation").clone());
                fields.insert("state".into(), "open".into());
                fields.insert("facts".into(), json!(facts));
                let again = v.its("diagnosis").find(|d| d.text("code") == code);
                let row = match again {
                    Some(d) => {
                        fields.insert("end_reason".into(), Json::Null);
                        DecisionRow::Update { id: d.id, prev: d.rev, fields }
                    }
                    None => {
                        fields.insert("target".into(), id_text(w.id).into());
                        fields.insert("instance".into(), id_text(i.id).into());
                        fields.insert("code".into(), code.into());
                        DecisionRow::Insert { id: v.fresh[0], kind: "diagnosis".to_owned(), name: format!("{}/{}", w.name, code.to_lowercase()), fields }
                    }
                };
                (vec![row], why)
            }
            Decided::End { reason, why } => {
                let mut fields = Map::new();
                fields.insert("state".into(), "ended".into());
                fields.insert("end_reason".into(), reason.into());
                (open.map(|d| DecisionRow::Update { id: d.id, prev: d.rev, fields }).into_iter().collect(), why)
            }
            Decided::Forget(why) => (v.its("diagnosis").map(|d| DecisionRow::End { id: d.id, prev: d.rev }).collect(), why),
        };
        if rows.is_empty() {
            return Answer::Nothing { why: reason };
        }
        let reads = [w].into_iter().chain(i).chain(v.all("diagnosis")).map(|r| Read { id: r.id, rev: r.rev }).collect();
        Answer::Write(Decision { reason, reads, rows })
    }
}
