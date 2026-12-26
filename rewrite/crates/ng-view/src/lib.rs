//! What a person reads: views, explain, problems, what-if. A reason becomes words here and nowhere
//! else (ADR 0017).
//!
//! Each answer takes the caller's token and the request's query. `ng-authz` judges both and holds
//! the caller's turn; the answer is then made at the newest point of the store, whose index it
//! has, by the rules in `sight`. Nothing here writes, and what-if and explain are the controllers'
//! own functions, asked as the runtime asks them.
#![forbid(unsafe_code)]

mod backups;
mod few;
mod output;
mod restores;
mod sight;
mod suppose;
mod words;

pub use output::{Printed, Wanted};

use few::Few;
use ng_apitypes::{ControllerNow, Controllers, Doing, Explained, Index, InstanceNow, NodeState, Outcome, OutcomeState, Outcomes, Page, Problems, Says, Stopped};
use ng_authz::{About, Asker, Of, Reads, Reply, come_again, fault_to_root, hidden, refusal};
use ng_control::{Control, Inquiry, Standing};
use ng_kinds::Runs;
use ng_model::Id;
use sight::{Sight, of_kind};
use std::collections::HashMap;
use std::time::Duration;
use tokio::time::Instant;

type Query = HashMap<String, String>;

/// The longest that an answer waits for something to happen: under what the API's door lets a
/// connection be silent.
const LONGEST: Duration = Duration::from_secs(30);
/// How many answers one actor may have waiting at once.
const WAITING: usize = 8;
/// How many asks for output one actor may have at nodes at once, of the 8 that a session answers.
const PRINTING: usize = 2;
/// How soon after one look at the store a waiting answer looks again: it goes from the first to the
/// last, twice as long each time.
const LOOK: (Duration, Duration) = (Duration::from_millis(100), Duration::from_secs(1));

/// The runtime's controllers and what nodes say, for the answers that rest on them. Cheap to
/// clone.
#[derive(Clone)]
pub struct Views {
    control: Control,
    waiting: Few,
    supposing: Few,
    printing: Few,
}

fn whole(answer: impl serde::Serialize) -> Reply {
    serde_json::to_value(answer).map_or_else(|e| ng_authz::fault(&e.to_string()), |json| (200, json))
}

/// How long a query lets its answer wait.
fn patience(q: &Query) -> Result<Duration, Reply> {
    let Some(ms) = q.get("wait_ms") else { return Ok(Duration::ZERO) };
    let ms = ms.parse().map_err(|_| refusal(400, "A0400", &format!("wait_ms {ms:?} is not a number of milliseconds")))?;
    Ok(Duration::from_millis(ms).min(LONGEST))
}

impl Views {
    pub fn new(control: Control) -> Views {
        Views { control, waiting: Few::default(), supposing: Few::default(), printing: Few::default() }
    }

    /// An answer made of what an object is now.
    async fn about<T: serde::Serialize>(&self, asker: &Asker, id: Id, f: impl FnOnce(&Sight<'_>, &ng_control::Seen, &[ng_control::Seen]) -> Result<T, String>) -> Reply {
        let made = |q: &Inquiry<'_>| {
            let sight = Sight::new(asker, q);
            let o = q.look().object(id)?.ok_or("an object that was read is not there")?;
            f(&sight, &o, &q.look().decisions(id)?)
        };
        self.control.inquire(asker.actor(), None, made).await.map_or_else(|e| fault(asker, &e), whole)
    }

    /// One object: what became of it, what of it runs, where its volumes are, whom it lets in, what is
    /// wrong with it, and what each controller says of it now.
    pub async fn explain(&self, reads: &Reads, token: &str, q: &Query) -> Reply {
        let asker = match reads.ask(token, Of::Object, q).await {
            Ok(asker) => asker,
            Err(reply) => return reply,
        };
        let About::Object { id, .. } = *asker.about() else { return hidden() };
        let made = |s: &Sight<'_>, o: &ng_control::Seen, rows: &[ng_control::Seen]| {
            let (instances, problems) = now(s, rows)?;
            let outcome = if o.target.is_none() { Some(beside(s.outcome(o)?, &instances)) } else { None };
            Ok(Explained { index: s.index(), object: s.brief(o)?, outcome, instances, volumes: s.volumes(o, rows)?, backup: if o.kind == "volume" && o.live() { Some(s.backed_up(o)?) } else { None }, lets_in: s.lets_in(o)?, problems, left_out: s.left_out(o, rows)?, controllers: s.controllers(o, rows)? })
        };
        self.about(&asker, id, made).await
    }

    /// A workload on one page.
    pub async fn view(&self, reads: &Reads, token: &str, q: &Query) -> Reply {
        let asker = match reads.ask(token, Of::Workload, q).await {
            Ok(asker) => asker,
            Err(reply) => return reply,
        };
        let About::Object { id, shown } = asker.about() else { return hidden() };
        let object = match serde_json::from_value(shown.clone()) {
            Ok(object) => object,
            Err(e) => return fault(&asker, &e.to_string()),
        };
        let made = |s: &Sight<'_>, o: &ng_control::Seen, rows: &[ng_control::Seen]| {
            let (instances, problems) = now(s, rows)?;
            let held = s.controllers(o, rows)?.into_iter().filter(|c| matches!(c.now, Says::Held { .. })).collect();
            Ok(Page { index: s.index(), object, outcome: Some(beside(s.outcome(o)?, &instances)), instances, problems, held })
        };
        self.about(&asker, *id, made).await
    }

    /// Every open diagnosis of a tenant and of those below it, each with what it comes from. No
    /// controller is asked: a page of them would ask about every workload.
    pub async fn problems(&self, reads: &Reads, token: &str, q: &Query) -> Reply {
        let asker = match reads.ask(token, Of::Tenant, q).await {
            Ok(asker) => asker,
            Err(reply) => return reply,
        };
        let About::Tenant { id, .. } = *asker.about() else { return hidden() };
        let made = |q: &Inquiry<'_>| {
            let sight = Sight::new(&asker, q);
            let all = sight.knows([q.look().below(id, "diagnosis")?, q.look().below(id, "instance")?].concat());
            let mut problems = all.iter().map(|d| sight.known(d)).collect::<Result<Vec<_>, _>>()?;
            problems.sort_by(|a, b| (&a.tenant, &a.kind, &a.name, &a.code).cmp(&(&b.tenant, &b.kind, &b.name, &b.code)));
            Ok(Problems { index: sight.index(), problems })
        };
        self.control.inquire(asker.actor(), None, made).await.map_or_else(|e| fault(&asker, &e), whole)
    }

    /// The outcome of each object that a changeset wrote and the caller may read. With `wait_ms` it comes when none
    /// progresses, or when that time is over. While it waits it holds no turn and no connection of
    /// the store, and the token is judged again at each look.
    pub async fn outcomes(&self, reads: &Reads, token: &str, q: &Query) -> Reply {
        let patience = match patience(q) {
            Ok(patience) => patience,
            Err(reply) => return reply,
        };
        let until = Instant::now() + patience;
        let mut applied = self.control.applied();
        let (mut one, mut last, mut pause) = (None, None, LOOK.0);
        loop {
            applied.borrow_and_update();
            match self.outcomes_now(reads, token, q).await {
                Ok((actor, answer)) => {
                    let decided = answer.outcomes.iter().all(|o| o.state != OutcomeState::Progressing);
                    if decided || Instant::now() >= until {
                        return whole(answer);
                    }
                    if one.is_none() {
                        one = self.waiting.one(actor, WAITING);
                        if one.is_none() {
                            return come_again("Q0103", &format!("you have {WAITING} questions waiting for outcomes, as many as you may"), 1000);
                        }
                    }
                    last = Some(answer);
                }
                // The readers are taken: it has an answer already, and looks again later.
                Err((429 | 503, _)) if last.is_some() => {}
                Err(reply) => return reply,
            }
            let look = tokio::time::sleep(pause);
            pause = (pause * 2).min(LOOK.1);
            // The writes come one after another, so it looks once for all that came meanwhile.
            let moved = async {
                look.await;
                applied.changed().await.is_ok()
            };
            if tokio::time::timeout_at(until, moved).await.is_err() {
                // One last look tells what it waits for as it is now.
                return match (self.outcomes_now(reads, token, q).await, last) {
                    (Ok((_, answer)), _) => whole(answer),
                    (Err((429 | 503, _)), Some(answer)) => whole(answer),
                    (Err(reply), _) => reply,
                };
            }
        }
    }

    async fn outcomes_now(&self, reads: &Reads, token: &str, q: &Query) -> Result<(Id, Outcomes), Reply> {
        let asker = reads.ask(token, Of::Changeset, q).await?;
        let About::Changeset { id, index } = *asker.about() else { return Err(hidden()) };
        let made = |q: &Inquiry<'_>| {
            let sight = Sight::new(&asker, q);
            let wrote = q.look().wrote(index)?;
            let outcomes = wrote.iter().filter(|o| asker.sees_kind(&o.kind)).map(|o| sight.outcome(o)).collect::<Result<_, _>>()?;
            Ok(Outcomes { changeset: ng_apitypes::Id(id), index: sight.index(), outcomes })
        };
        self.control.inquire(asker.actor(), None, made).await.map(|answer| (asker.actor(), answer)).map_err(|e| fault(&asker, &e))
    }

    /// The controllers and what each has done. The caller is known to be a root admin.
    pub async fn controllers(&self) -> Reply {
        let one = |s: Standing| ControllerNow {
            name: s.name,
            runs: match s.runs {
                Runs::Runtime => "runtime",
                Runs::Session => "session",
            }
            .to_owned(),
            built: s.built,
            asked: s.asked,
            written: s.written,
            refused: s.refused,
            missed: s.missed,
            waiting: s.waiting,
            held: s.held,
        };
        match self.control.standing().await {
            Ok(s) => {
                let index = |n: u64| Index { generation: s.generation.0, n };
                let stopped = s.stopped.as_ref().map(|x| Stopped { at: x.at.map(|at| index(at.0)), for_ms: x.for_ms, error: x.error.clone() });
                let (index, controllers) = (index(s.index.0), s.controllers.into_iter().map(one).collect());
                whole(Controllers { index, controllers, left_out: s.left_out, audits: s.audits, stopped })
            }
            Err(e) => fault_to_root(&e),
        }
    }
}

/// A failure inside the control plane. What it says may name what is not the asker's.
fn fault(asker: &Asker, e: &str) -> Reply {
    if asker.root() { fault_to_root(e) } else { ng_authz::fault(e) }
}

/// An outcome is decided once, and what ran for it may have ended since.
fn beside(mut is: Outcome, instances: &[InstanceNow]) -> Outcome {
    let idle = |i: &InstanceNow| match (i.state.as_str(), i.node_state, i.doing) {
        ("waiting", ..) => true,
        ("placed" | "backoff", NodeState::Heard { .. }, doing) => !matches!(doing, Some(Doing::Ready | Doing::NotReady | Doing::Stopping)),
        _ => false,
    };
    if is.state == OutcomeState::Converged && !instances.is_empty() && instances.iter().all(idle) {
        is.why += words::NOTHING_RUNS;
    }
    is
}

/// What of an object runs, and what is wrong with it. `rows` are the decisions about it.
fn now(s: &Sight<'_>, rows: &[ng_control::Seen]) -> Result<(Vec<ng_apitypes::InstanceNow>, Vec<ng_apitypes::Problem>), String> {
    let instances = of_kind(rows, "instance").map(|i| s.instance(i, rows)).collect::<Result<_, _>>()?;
    let problems = s.knows(rows.to_vec()).iter().map(|d| s.known(d)).collect::<Result<_, _>>()?;
    Ok((instances, problems))
}
