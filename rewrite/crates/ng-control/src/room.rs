//! The memory each node may still be given, and what it delivers. Kept as nodes and placements
//! change, so that no question reads every placement. Admission judges room again in its turn
//! (D0101): a figure here that lags costs a second question, and never memory a node has not.

use crate::{Look, Seen};
use ng_decide::instances::{PER_INSTANCE, free};
use ng_model::{Id, Row, State};
use ng_nodeproto::v1::Delivers;
use std::collections::BTreeMap;

/// What a node said of itself.
pub(crate) struct Facts {
    offered: i64,
    kept: i64,
    delivers: Vec<Delivers>,
}

/// What a row of one of the three kinds comes to. None: it is no more.
pub(crate) enum Moved {
    /// By its identity, with the memory its object allows, in tenths of what it has.
    Node(Id, Option<(String, i64)>),
    /// By the node's name.
    Facts(String, Option<Facts>),
    /// By its identity, with its node's name and what it is charged there.
    Placement(Id, Option<(String, i64)>),
}

/// The kinds the figures are made from.
pub(crate) const KINDS: [&str; 3] = ["node", "node_facts", "placement"];

fn tenths(allowed: &str) -> i64 {
    allowed.replace('.', "").parse().unwrap_or(10)
}

fn delivers(name: &str) -> Option<Delivers> {
    Some(match name {
        "scratch" => Delivers::Scratch,
        "files" => Delivers::Files,
        "secrets" => Delivers::Secrets,
        "volumes" => Delivers::Volumes,
        "calls" => Delivers::Calls,
        "outside" => Delivers::Outside,
        "ipv4-relay" => Delivers::Ipv4Relay,
        // What a later release added is asked for by nothing here.
        _ => return None,
    })
}

/// What a placement is charged on its node.
pub(crate) fn charge(placement: &Seen) -> i64 {
    placement.int("memory").saturating_add(PER_INSTANCE)
}

impl Moved {
    /// `kind` is the row's. None: the figures do not rest on it.
    pub fn of(look: &Look<'_>, row: &Row, kind: &str) -> Result<Option<Moved>, String> {
        if !KINDS.contains(&kind) {
            return Ok(None);
        }
        let r = look.seen(row)?;
        let live = row.state == State::Live;
        Ok(Some(match kind {
            "node" => Moved::Node(r.id, live.then(|| (r.name.clone(), tenths(r.text("memory_overcommit"))))),
            "node_facts" => {
                let memory = r.value("memory");
                let figure = |name: &str| memory[name].as_i64().unwrap_or(0);
                let named = r.value("delivers").as_array().into_iter().flatten().filter_map(|d| delivers(d.as_str()?));
                Moved::Facts(r.name.clone(), live.then(|| Facts { offered: figure("offered"), kept: figure("kept"), delivers: named.collect() }))
            }
            _ => Moved::Placement(r.id, live.then(|| (r.text("node").to_owned(), charge(&r)))),
        }))
    }
}

/// Every node, with what is placed on it.
#[derive(Default)]
pub(crate) struct Room {
    nodes: BTreeMap<Id, (String, i64)>,
    facts: BTreeMap<String, Facts>,
    placements: BTreeMap<Id, (String, i64)>,
    /// The sum of the placements' charges, by the node's name.
    charged: BTreeMap<String, i64>,
}

impl Room {
    pub fn read(look: &Look<'_>) -> Result<Room, String> {
        let mut room = Room::default();
        for kind in KINDS {
            let rows = look.everywhere(kind)?;
            let moved = rows.iter().map(|row| Moved::of(look, row, kind)).collect::<Result<Vec<_>, _>>()?;
            room.apply(moved.into_iter().flatten().collect());
        }
        Ok(room)
    }

    /// What may still be given to the node with this name, and what it delivers. A node that has
    /// said nothing of itself is given nothing.
    pub fn of(&self, name: &str) -> (i64, &[Delivers]) {
        let tenths = self.nodes.values().find(|(n, _)| n == name).map(|(_, t)| *t);
        match (tenths, self.facts.get(name)) {
            (Some(tenths), Some(f)) => (free(f.offered, f.kept, tenths, self.charged.get(name).copied().unwrap_or(0)), &f.delivers),
            (_, _) => (0, &[]),
        }
    }

    /// The live node with a name.
    pub fn named(&self, name: &str) -> Option<Id> {
        self.nodes.iter().find(|(_, (n, _))| n == name).map(|(id, _)| *id)
    }

    /// Applies what changed as one. Gives what each node that now has more had and has: one that
    /// was not there had nothing at all.
    pub fn apply(&mut self, moved: Vec<Moved>) -> Vec<(i64, i64)> {
        let had = |room: &Room, name: &str| if room.named(name).is_some() && room.facts.contains_key(name) { room.of(name).0 } else { i64::MIN };
        let mut before: BTreeMap<String, i64> = BTreeMap::new();
        let mut touch = |room: &Room, name: &str| {
            if !before.contains_key(name) {
                before.insert(name.to_owned(), had(room, name));
            }
        };
        for m in moved {
            match m {
                Moved::Node(id, now) => {
                    for name in self.nodes.get(&id).into_iter().chain(&now).map(|(name, _)| name.clone()).collect::<Vec<_>>() {
                        touch(self, &name);
                    }
                    match now {
                        Some(node) => self.nodes.insert(id, node),
                        None => self.nodes.remove(&id),
                    };
                }
                Moved::Facts(name, now) => {
                    touch(self, &name);
                    match now {
                        Some(facts) => self.facts.insert(name, facts),
                        None => self.facts.remove(&name),
                    };
                }
                Moved::Placement(id, now) => {
                    if let Some((node, n)) = self.placements.remove(&id) {
                        touch(self, &node);
                        *self.charged.entry(node).or_default() -= n;
                    }
                    if let Some((node, n)) = now {
                        touch(self, &node);
                        *self.charged.entry(node.clone()).or_default() += n;
                        self.placements.insert(id, (node, n));
                    }
                }
            }
        }
        before.into_iter().map(|(name, was)| (was, had(self, &name))).filter(|(was, now)| now > was).collect()
    }
}
