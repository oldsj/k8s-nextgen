//! What is still to be asked, in turns by tenant: one tenant's thousand changes do not hold up
//! another's one.

use ng_model::Id;
use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::ops::Bound::{Excluded, Unbounded};

/// An object, and a controller by its place in the order.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) struct Ask {
    pub object: Id,
    pub controller: usize,
}

/// One tenant's: its objects in the order they came, each with the controllers to ask about it.
#[derive(Default)]
struct Lane {
    objects: VecDeque<Id>,
    asks: BTreeMap<Id, BTreeSet<usize>>,
}

/// A lane for each tenant below the root, and one for the root's own objects.
#[derive(Default)]
pub(crate) struct Turns {
    lanes: BTreeMap<Id, Lane>,
    last: Option<Id>,
}

impl Turns {
    pub fn add(&mut self, lane: Id, ask: Ask) {
        let lane = self.lanes.entry(lane).or_default();
        let asks = lane.asks.entry(ask.object).or_default();
        if asks.is_empty() {
            lane.objects.push_back(ask.object);
        }
        asks.insert(ask.controller);
    }

    pub fn is_empty(&self) -> bool {
        self.lanes.is_empty()
    }

    /// The next one, with its lane: the lane after the one served last, its first object, and the
    /// first controller of that object's. An object with more to ask goes behind the others.
    pub fn next(&mut self) -> Option<(Id, Ask)> {
        let after = |last: Id| self.lanes.range((Excluded(last), Unbounded)).next().map(|(id, _)| *id);
        let id = self.last.and_then(after).or_else(|| self.lanes.keys().next().copied())?;
        self.last = Some(id);
        let lane = self.lanes.get_mut(&id)?;
        let object = lane.objects.pop_front()?;
        let mut asks = lane.asks.remove(&object)?;
        let controller = asks.pop_first()?;
        if !asks.is_empty() {
            lane.asks.insert(object, asks);
            lane.objects.push_back(object);
        }
        if lane.objects.is_empty() {
            self.lanes.remove(&id);
        }
        Some((id, Ask { object, controller }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tenants_take_turns_and_a_controller_that_writes_comes_before_one_that_reads() {
        let id = |n| Id([n; 16]);
        let ask = |object, controller| Ask { object: id(object), controller };
        let mut t = Turns::default();
        for object in 10..13 {
            t.add(id(1), ask(object, 1));
        }
        t.add(id(1), ask(10, 0));
        t.add(id(1), ask(10, 0));
        assert_eq!(t.next(), Some((id(1), ask(10, 0))));
        t.add(id(2), ask(20, 0));
        let rest: Vec<_> = std::iter::from_fn(|| t.next()).map(|(_, a)| a).collect();
        assert_eq!(rest, [ask(20, 0), ask(11, 1), ask(12, 1), ask(10, 1)]);
        assert!(t.is_empty());
    }
}
