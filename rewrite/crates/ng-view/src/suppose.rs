//! What would come of a node's loss: every controller asked twice at one reading of the clock, as
//! things are and as if the node were lost. Only what differs is told, and nothing is written.

use crate::sight::Sight;
use crate::{Views, whole, words};
use ng_apitypes::{Json, Map, NodeForm, Outcome, Problem, Then, WhatIf};
use ng_authz::{Of, Reads, Reply, come_again, fault_to_root, hidden, refusal};
use ng_control::{Answer, Asked, DecisionRow, Inquiry, NodeState, Says, Seen, Side, Suppose};
use ng_model::Id;
use std::collections::{BTreeMap, BTreeSet, HashMap};

/// The most objects that one what-if asks about. Each is asked twice, within the 5 s that one read
/// of the store may take: 1,400 took 0.9 s on a virtual machine with 4 processors.
const MOST: usize = 2_000;
/// Whoever asks: one is answered at a time.
const EVERYONE: Id = Id([0; 16]);

/// The rows of a decision that a controller makes, or would when its budget lets it.
fn rows(a: &Asked) -> &[DecisionRow] {
    match &a.says {
        Says::Answer(Answer::Write(d)) => &d.rows,
        Says::Held { decision, .. } => &decision.rows,
        Says::Answer(Answer::Nothing { .. } | Answer::Wait { .. } | Answer::Step { .. }) | Says::Failed(_) | Says::NotBuilt => &[],
    }
}

fn facts(of: &Json) -> BTreeMap<String, String> {
    of.as_object().into_iter().flatten().filter_map(|(name, v)| Some((name.clone(), v.as_str()?.to_owned()))).collect()
}

/// What rows of diagnoses and of outcomes would come to.
#[derive(Default)]
struct Come {
    opens: Vec<Problem>,
    ends: Vec<Problem>,
    outcomes: Vec<Outcome>,
}

impl Come {
    fn add(&mut self, sight: &Sight<'_>, o: &Seen, row: &DecisionRow) -> Result<(), String> {
        let (was, kind, fields): (Option<Seen>, String, &Map<String, Json>) = match row {
            DecisionRow::Insert { kind, fields, .. } => (None, kind.clone(), fields),
            DecisionRow::Update { id, fields, .. } => {
                let was = sight.look().object(*id)?;
                let kind = was.as_ref().map(|w| w.kind.clone()).unwrap_or_default();
                (was, kind, fields)
            }
            DecisionRow::End { .. } => return Ok(()),
        };
        let text = |name: &str| fields.get(name).and_then(Json::as_str).or(was.as_ref().map(|w| w.text(name))).unwrap_or_default();
        match (kind.as_str(), text("state")) {
            ("diagnosis", "open") => self.opens.push(sight.problem(o, text("code"), facts(&fields["facts"]), sight.clocks().0)?),
            ("diagnosis", _) => {
                let code = text("code");
                let of = was.as_ref().map(|w| facts(w.value("facts"))).unwrap_or_default();
                self.ends.push(sight.problem(o, code, of, sight.clocks().0)?);
            }
            ("outcome", state) if state != "progressing" => {
                let evidence = fields.get("evidence").map(facts).unwrap_or_default();
                let (state, why, diagnosis) = sight.decided(o, state, text("reason"), text("superseded_by"), &evidence)?;
                let rev = text("target_rev").parse()?;
                self.outcomes.push(Outcome { kind: o.kind.clone(), name: o.name.clone(), id: ng_apitypes::Id(o.id), rev, state, why, diagnosis, not_known: None });
            }
            _ => {}
        }
        Ok(())
    }
}

fn answer(sight: &Sight<'_>, q: &Inquiry<'_>, name: &str, form: NodeForm) -> Result<WhatIf, String> {
    let (mut objects, mut come) = (Vec::new(), Come::default());
    for id in q.rest_on_nodes()? {
        let (now, then) = (q.asked(id, Side::Now)?, q.asked(id, Side::Then)?);
        let mut object = None;
        for (now, then) in now.iter().zip(&then) {
            // Whoever asks reads the root, so no node is without its name.
            let (is, would) = (sight.says(&BTreeSet::new(), &now.says)?, sight.says(&BTreeSet::new(), &then.says)?);
            if is == would {
                continue;
            }
            let (o, node) = match object.take() {
                Some(known) => known,
                None => {
                    let o = q.look().object(id)?.ok_or("an object that was asked about is not there")?;
                    let node = q.look().decisions(id)?.iter().find(|r| r.kind == "instance" || r.kind == "volume_node").map(|r| r.text("node").to_owned());
                    (o, node)
                }
            };
            for row in rows(then).iter().filter(|r| !rows(now).contains(r)) {
                come.add(sight, &o, row)?;
            }
            let clocks = sight.clocks();
            let words = format!("{} {}: {} now {}; then it {}", o.kind, o.name, then.controller, words::says(&is, clocks), words::says(&would, clocks));
            objects.push(Then { tenant: sight.tenant(o.tenant)?.0.to_string(), kind: o.kind.clone(), name: o.name.clone(), node: node.clone(), controller: then.controller.clone(), now: is, then: would, words });
            object = Some((o, node));
        }
    }
    let taken = match form {
        NodeForm::Silent => format!("the node is taken to have been silent for {}, as long as is waited before anything is said of it", words::length(q.times().silent_after)),
        NodeForm::Rebooted => "the node is taken to have come back at once, and to have lost all that it ran".to_owned(),
    };
    let limits = [
        taken,
        "only what is decided first is told: what follows from that, such as for a workload that calls one of these, is not".to_owned(),
        "what comes with time alone is not told".to_owned(),
        "no workload is moved to another node: this release has each wait for its own, until that is removed".to_owned(),
    ];
    let Come { opens, ends, outcomes } = come;
    Ok(WhatIf { index: sight.index(), node: name.to_owned(), form, objects, opens, ends, outcomes, limits: limits.to_vec() })
}

impl Views {
    /// What would come of a node's loss, for whoever reads the root.
    pub async fn what_if(&self, reads: &Reads, token: &str, q: &HashMap<String, String>) -> Reply {
        let asker = match reads.ask(token, Of::Cluster, q).await {
            Ok(asker) => asker,
            Err(reply) => return reply,
        };
        let bad = |msg: &str| refusal(400, "A0400", msg);
        let Some(name) = q.get("node") else { return bad("node is missing: the node that is lost") };
        let form: NodeForm = match q.get("form").map(|f| serde_json::from_value(Json::String(f.clone()))) {
            Some(Ok(form)) => form,
            Some(Err(_)) | None => return bad("form is missing or unknown: silent, or rebooted"),
        };
        let Some(_one) = self.supposing.one(EVERYONE, 1) else {
            return come_again("Q0103", "another what-if is being answered, and one is at a time", 1000);
        };
        let node = match self.control.read_for(asker.actor(), |look| look.named("node", name)).await {
            Ok(Some(node)) => node.id,
            Ok(None) => return hidden(),
            Err(e) => return fault_to_root(&e),
        };
        let supposed = match form {
            NodeForm::Silent => ng_control::NodeForm::Silent,
            NodeForm::Rebooted => ng_control::NodeForm::Rebooted,
        };
        let made = |q: &Inquiry<'_>| {
            if form == NodeForm::Rebooted && !matches!(q.state(node)?, NodeState::Heard { .. }) {
                return Ok(refusal(409, "A0409", &format!("node {name} is not heard now, so what a restart of its machine would end is not known")));
            }
            let objects = q.rest_on_nodes()?.len();
            if objects > MOST {
                return Ok(refusal(422, "A0422", &format!("this would ask about {objects} objects, and may about {MOST}")));
            }
            answer(&Sight::new(&asker, q), q, name, form).map(whole)
        };
        self.control.inquire(asker.actor(), Some(Suppose::Node { node, form: supposed }), made).await.unwrap_or_else(|e| fault_to_root(&e))
    }
}
