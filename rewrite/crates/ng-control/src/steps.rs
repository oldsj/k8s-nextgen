//! The steps with outside systems that controllers answered. Each is taken in a task of its own, so
//! that one which takes long holds up no question. All of it can be lost: whoever still wants a
//! step answers it again.

use crate::runtime::Control;
use crate::turns::{Ask, Turns};
use crate::{System, Took, unanswered};
use ng_model::Id;
use serde_json::Value as Json;
use std::collections::BTreeMap;
use std::sync::Arc;
use tokio::task::{self, JoinError, JoinSet};

/// The most that run at once, for all objects and systems.
const AT_ONCE: usize = 8;

/// An object, and the system that a step of it is with. There is one at a time for the two.
pub(crate) type With = (Id, &'static str);

#[derive(Default)]
pub(crate) struct Steps {
    /// What is asked for and has not begun, in turns by tenant as questions are.
    turns: Turns,
    wanted: BTreeMap<Ask, (Arc<dyn System>, Json)>,
    running: BTreeMap<task::Id, (With, Json)>,
    /// Each gives what was said, and when on the running clock. They end with this.
    tasks: JoinSet<(Json, i64)>,
}

impl Steps {
    /// Takes this when its turn comes, in place of what the question wanted before.
    pub fn want(&mut self, lane: Id, ask: Ask, system: Arc<dyn System>, step: Json) {
        self.wanted.insert(ask, (system, step));
        self.turns.add(lane, ask);
    }

    /// The question wants none any more. One that runs already goes on to its end.
    pub fn forget(&mut self, ask: Ask) {
        self.wanted.remove(&ask);
    }

    /// Begins as many as may run.
    pub fn begin(&mut self, control: &Control) {
        while self.running.len() < AT_ONCE {
            let Some((_, ask)) = self.turns.next() else { return };
            let Some((system, step)) = self.wanted.remove(&ask) else { continue };
            let with = (ask.object, system.name());
            // The end of that one asks this question again too.
            if self.running.values().any(|(w, _)| *w == with) {
                continue;
            }
            let (control, limit, asked) = (control.clone(), control.longest_step(), step.clone());
            let task = self.tasks.spawn(async move {
                let said = tokio::time::timeout(limit, system.take(ask.object, asked)).await;
                (said.unwrap_or_else(|_| unanswered(&format!("no answer came within {} s", limit.as_secs()))), control.running())
            });
            self.running.insert(task.id(), (with, step));
        }
    }

    /// The next that ends. None: none runs.
    pub async fn ends(&mut self, control: &Control) -> Option<(With, Took)> {
        let done = self.tasks.join_next_with_id().await?;
        self.over(control, done)
    }

    /// One that has ended by now.
    pub fn ended(&mut self, control: &Control) -> Option<(With, Took)> {
        let done = self.tasks.try_join_next_with_id()?;
        self.over(control, done)
    }

    fn over(&mut self, control: &Control, done: Result<(task::Id, (Json, i64)), JoinError>) -> Option<(With, Took)> {
        let (id, (said, at)) = done.unwrap_or_else(|e| (e.id(), (unanswered("the system came to a fault in its code"), control.running())));
        let (with, step) = self.running.remove(&id)?;
        Some((with, Took { step, said, at }))
    }
}
