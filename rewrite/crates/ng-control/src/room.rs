//! What each node may still be given, in memory and in room for volumes, and what it delivers.
//! Kept as rows change, so that no question reads every placement. Admission judges room again in
//! its turn (D0101): a figure here that lags costs a second question, and never what a node has not.

use crate::{Look, Seen};
use ng_decide::instances::{PER_INSTANCE, free, group_free};
use ng_model::{Id, Row, State};
use ng_nodeproto::v1::Delivers;
use std::collections::BTreeMap;

/// What a node said of itself.
pub(crate) struct Facts {
    offered: i64,
    kept: i64,
    /// Used and free of its volume group. None: it has none.
    group: Option<(i64, i64)>,
    delivers: Vec<Delivers>,
}

/// What a row of one of the kinds comes to. None: it is no more.
pub(crate) enum Moved {
    /// By its identity, with the memory its object allows, in tenths of what it has.
    Node(Id, Option<(String, i64)>),
    /// By the node's name.
    Facts(String, Option<Facts>),
    /// What a placement or a volume takes of its node, by the row's identity.
    Taken(Id, Option<Taken>),
    /// The size a volume declares. One that is deleted takes what it did until its node has none of it.
    Size(Id, i64),
}

pub(crate) struct Taken {
    node: String,
    memory: i64,
    /// The volume that is fixed there, and its size.
    volume: Option<(Id, i64)>,
    /// Of a volume that is set aside there: its place among those that go before their time.
    aside: Option<Turn>,
}

/// What is being removed comes before all that is not, and then what was set aside first.
type Turn = (bool, i64);

/// What a node may still be given.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct Given {
    pub memory: i64,
    pub volumes: i64,
}

impl Given {
    pub fn has(self, memory: u64, volumes: u64) -> bool {
        let reaches = |free: i64, need: u64| need == 0 || u64::try_from(free).is_ok_and(|free| free >= need);
        reaches(self.memory, memory) && reaches(self.volumes, volumes)
    }
}

/// The kinds the figures are made from.
const KINDS: [&str; 4] = ["node", "node_facts", "placement", "volume_node"];

/// Whether a changed field is in the figures, and so ends the waits for room and no other.
pub(crate) fn counts(kind: &str, field: &str) -> bool {
    matches!((kind, field), ("node", "memory_overcommit") | ("node_facts", "memory" | "group"))
}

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
        if kind != "volume" && !KINDS.contains(&kind) {
            return Ok(None);
        }
        let r = look.seen(row)?;
        let live = row.state == State::Live;
        Ok(Some(match kind {
            "node" => Moved::Node(r.id, live.then(|| (r.name.clone(), tenths(r.text("memory_overcommit"))))),
            "node_facts" => {
                let figure = |of: &str, part: &str| r.value(of)[part].as_i64();
                let facts = || Facts {
                    offered: figure("memory", "offered").unwrap_or(0),
                    kept: figure("memory", "kept").unwrap_or(0),
                    group: figure("group", "used").zip(figure("group", "free")),
                    delivers: r.value("delivers").as_array().into_iter().flatten().filter_map(|d| delivers(d.as_str()?)).collect(),
                };
                Moved::Facts(r.name.clone(), live.then(facts))
            }
            "volume" => Moved::Size(r.id, r.int("size")),
            "volume_node" => {
                let volume = r.target.map(|id| look.object(id)).transpose()?.flatten().map(|x| (x.id, x.int("size")));
                let aside = matches!(r.text("state"), "aside" | "removing").then(|| (r.text("state") == "aside", r.int("due_ms")));
                Moved::Taken(r.id, live.then(|| Taken { node: r.text("node").to_owned(), memory: 0, volume, aside }))
            }
            _ => Moved::Taken(r.id, live.then(|| Taken { node: r.text("node").to_owned(), memory: charge(&r), volume: None, aside: None })),
        }))
    }
}

/// Every node, with what is on it.
#[derive(Default)]
pub(crate) struct Room {
    nodes: BTreeMap<Id, (String, i64)>,
    facts: BTreeMap<String, Facts>,
    taken: BTreeMap<Id, Taken>,
    /// The sums of what is taken, of memory and for volumes, by the node's name.
    sums: BTreeMap<String, (i64, i64)>,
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
    pub fn of(&self, name: &str) -> (Given, &[Delivers]) {
        let tenths = self.nodes.values().find(|(n, _)| n == name).map(|(_, t)| *t);
        let (Some(tenths), Some(f)) = (tenths, self.facts.get(name)) else { return (Given::default(), &[]) };
        let (memory, volumes) = self.sums.get(name).copied().unwrap_or_default();
        let volumes = f.group.map_or(0, |(used, free)| group_free(used, free, volumes));
        (Given { memory: free(f.offered, f.kept, tenths, memory), volumes }, &f.delivers)
    }

    /// The row of the volume that goes first of those set aside on a node.
    pub fn first_aside(&self, node: &str) -> Option<Id> {
        let aside = self.taken.iter().filter(|(_, t)| t.node == node).filter_map(|(id, t)| Some((t.aside?, *id)));
        aside.min().map(|(_, id)| id)
    }

    /// The live node with a name.
    pub fn named(&self, name: &str) -> Option<Id> {
        self.nodes.iter().find(|(_, (n, _))| n == name).map(|(id, _)| *id)
    }

    fn sum(&mut self, of: &Taken, sign: i64) {
        let sums = self.sums.entry(of.node.clone()).or_default();
        sums.0 += sign * of.memory;
        sums.1 += sign * of.volume.map_or(0, |(_, bytes)| bytes);
    }

    /// Applies what changed as one. Gives what each node it is about could be given, and can: None
    /// for one that was not there.
    pub fn apply(&mut self, moved: Vec<Moved>) -> Vec<(Option<Given>, Given)> {
        let mut before: BTreeMap<String, Option<Given>> = BTreeMap::new();
        let mut touch = |room: &Room, name: &str| {
            if !before.contains_key(name) {
                let there = room.named(name).is_some() && room.facts.contains_key(name);
                before.insert(name.to_owned(), there.then(|| room.of(name).0));
            }
        };
        for m in moved {
            match m {
                Moved::Node(id, now) => {
                    for (name, _) in self.nodes.get(&id).into_iter().chain(&now) {
                        touch(self, name);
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
                Moved::Taken(id, now) => {
                    if let Some(was) = self.taken.remove(&id) {
                        touch(self, &was.node);
                        self.sum(&was, -1);
                    }
                    if let Some(now) = now {
                        touch(self, &now.node);
                        self.sum(&now, 1);
                        self.taken.insert(id, now);
                    }
                }
                Moved::Size(volume, bytes) => {
                    let of = self.taken.iter().find(|(_, t)| t.volume.is_some_and(|(id, was)| id == volume && was != bytes)).map(|(id, _)| *id);
                    if let Some((id, mut t)) = of.and_then(|id| self.taken.remove_entry(&id)) {
                        touch(self, &t.node);
                        self.sum(&t, -1);
                        t.volume = Some((volume, bytes));
                        self.sum(&t, 1);
                        self.taken.insert(id, t);
                    }
                }
            }
        }
        before.into_iter().map(|(name, was)| (was, self.of(&name).0)).collect()
    }
}
