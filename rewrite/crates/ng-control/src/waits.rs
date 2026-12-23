//! What is waited for, kept by what ends it, so that a cause costs the waits it ends and not those
//! there are.

use crate::room::Given;
use crate::turns::Ask;
use crate::{Clock, Now, Until};
use ng_model::{Id, Index};
use std::collections::{BTreeMap, BTreeSet};
use std::time::Duration;

/// Why a question waits.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Why {
    /// Its controller said so.
    Asked,
    /// Its decision is held by the budget.
    Held,
    /// It failed.
    Failed,
    /// For a step with an outside system: until it may be taken again, or, with nothing that is
    /// named, until it ends.
    Step,
}

pub(crate) struct Waiting {
    /// The one its object is in.
    pub lane: Id,
    pub why: Why,
    until: Vec<Until>,
}

const FIRST: Ask = Ask { object: Id([0; 16]), controller: 0 };

#[derive(Default)]
pub(crate) struct Waits {
    all: BTreeMap<Ask, Waiting>,
    running: BTreeSet<(i64, Ask)>,
    wall: BTreeSet<(i64, Ask)>,
    nodes: BTreeSet<(Id, Ask)>,
    applied: BTreeSet<(Id, Index, Ask)>,
    rows: BTreeSet<(Id, Ask)>,
    room: BTreeSet<Ask>,
}

impl Waits {
    /// Keeps a wait, in place of the question's last.
    pub fn insert(&mut self, ask: Ask, lane: Id, why: Why, until: Vec<Until>) {
        self.remove(ask);
        for u in &until {
            match u {
                Until::Time { at, clock: Clock::Running } => self.running.insert((*at, ask)),
                Until::Time { at, clock: Clock::Wall } => self.wall.insert((*at, ask)),
                Until::Node(node) => self.nodes.insert((*node, ask)),
                Until::Applied { node, at } => self.applied.insert((*node, *at, ask)),
                Until::Row(id) => self.rows.insert((*id, ask)),
                Until::Room { .. } => self.room.insert(ask),
            };
        }
        self.all.insert(ask, Waiting { lane, why, until });
    }

    pub fn remove(&mut self, ask: Ask) -> Option<Waiting> {
        let was = self.all.remove(&ask)?;
        for u in &was.until {
            match u {
                Until::Time { at, clock: Clock::Running } => self.running.remove(&(*at, ask)),
                Until::Time { at, clock: Clock::Wall } => self.wall.remove(&(*at, ask)),
                Until::Node(node) => self.nodes.remove(&(*node, ask)),
                Until::Applied { node, at } => self.applied.remove(&(*node, *at, ask)),
                Until::Row(id) => self.rows.remove(&(*id, ask)),
                Until::Room { .. } => self.room.remove(&ask),
            };
        }
        Some(was)
    }

    pub fn why(&self, ask: Ask) -> Option<Why> {
        self.all.get(&ask).map(|w| w.why)
    }

    pub fn everyone(&self) -> Vec<Ask> {
        self.all.keys().copied().collect()
    }

    pub fn on_time(&self, now: Now) -> Vec<Ask> {
        let come = |of: &BTreeSet<(i64, Ask)>, now: i64| of.range(..(now.saturating_add(1), FIRST)).map(|(_, ask)| *ask).collect::<Vec<_>>();
        [come(&self.running, now.running), come(&self.wall, now.wall)].concat()
    }

    pub fn on_node(&self, node: Id) -> Vec<Ask> {
        self.nodes.range((node, FIRST)..).take_while(|(id, _)| *id == node).map(|(_, ask)| *ask).collect()
    }

    pub fn on_applied(&self, node: Id, to: Index) -> Vec<Ask> {
        self.applied.range((node, Index(0), FIRST)..).take_while(|(id, at, _)| *id == node && *at <= to).map(|(.., ask)| *ask).collect()
    }

    pub fn on_row(&self, id: Id) -> Vec<Ask> {
        self.rows.range((id, FIRST)..).take_while(|(of, _)| *of == id).map(|(_, ask)| *ask).collect()
    }

    /// Those that a node has the room for now, and had not. `moved` is what each node that changed
    /// could be given, and can.
    pub fn on_room(&self, moved: &[(Option<Given>, Given)]) -> Vec<Ask> {
        if moved.is_empty() {
            return Vec::new();
        }
        let comes = |u: &Until| match u {
            Until::Room { memory, volumes } => moved.iter().any(|(was, now)| now.has(*memory, *volumes) && !was.is_some_and(|was| was.has(*memory, *volumes))),
            Until::Time { .. } | Until::Node(_) | Until::Applied { .. } | Until::Row(_) => false,
        };
        self.room.iter().filter(|ask| self.all.get(ask).is_some_and(|w| w.until.iter().any(comes))).copied().collect()
    }

    /// How long until the first time that ends one. The wall clock may be set forward, so a wait
    /// on it is looked at each minute.
    pub fn due(&self, now: Now) -> Option<Duration> {
        const LOOK: i64 = 60_000;
        let running = self.running.first().map(|(at, _)| at - now.running);
        let wall = self.wall.first().map(|(at, _)| (at - now.wall).min(LOOK));
        running.into_iter().chain(wall).min().map(millis)
    }
}

/// A length of time to sleep for, which is never none at all.
pub(crate) fn millis(ms: i64) -> Duration {
    Duration::from_millis(u64::try_from(ms).unwrap_or(0).max(1))
}
