//! What each node may still be given, in memory and in room for volumes, and what it delivers. A
//! node is its identity here, so what was on one that was removed counts for no other.
//! Kept as rows change, so that no question reads every placement. Admission judges room again in
//! its turn (D0101): a figure here that lags costs a second question, and never what a node has not.

use crate::{Look, Seen, parse_id};
use ng_decide::instances::{free, group_free};
use ng_model::{Id, Row, State};
use ng_nodeproto::v1::Delivers;
use std::collections::{BTreeMap, BTreeSet};

/// What a node said of itself.
pub(crate) struct Facts {
    offered: i64,
    kept: i64,
    /// Used and free of its volume group. None: it has none.
    group: Option<(i64, i64)>,
    delivers: Vec<Delivers>,
    /// The isolation classes that it runs.
    classes: Vec<String>,
}

/// What a row of one of the kinds comes to. None: it is no more.
pub(crate) enum Moved {
    /// By its identity, with the memory its object allows, in tenths of what it has.
    Node(Id, Option<i64>),
    /// By the row's identity, with the node's: a row that ended does not say whose it was.
    Facts(Id, Option<(Id, Facts)>),
    /// What a placement, an instance or a volume takes of its node, by the row's identity.
    Taken(Id, Option<Taken>),
    /// What a volume takes ([`takes`]). One that is deleted takes what it did until its node has none of it.
    Size(Id, i64),
}

pub(crate) struct Taken {
    node: Id,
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
const KINDS: [&str; 5] = ["node", "node_facts", "placement", "instance", "volume_node"];

/// Whether a changed field is in the figures, and so ends the waits for room and no other.
pub(crate) fn counts(kind: &str, field: &str) -> bool {
    matches!((kind, field), ("node", "memory_overcommit") | ("node_facts", "memory" | "group"))
}

fn tenths(allowed: &str) -> i64 {
    allowed.replace('.', "").parse().unwrap_or(10)
}

/// What a volume takes of its group. One that is to become of a copy takes nothing beside it.
fn takes(volume: &Seen, whole: bool) -> i64 {
    if whole || volume.text("from_copy").is_empty() { volume.int("size") } else { 0 }
}

impl Moved {
    /// `kind` is the row's. None: the figures do not rest on it.
    pub fn of(look: &Look<'_>, row: &Row, kind: &str) -> Result<Option<Moved>, String> {
        if kind != "volume" && !KINDS.contains(&kind) {
            return Ok(None);
        }
        let r = look.seen(row)?;
        let live = row.state == State::Live;
        // None too of a row that ended.
        let on = if live && kind != "node" && kind != "volume" { look.node_of(r.id)? } else { None };
        Ok(Some(match kind {
            "node" => Moved::Node(r.id, live.then(|| tenths(r.text("memory_overcommit")))),
            "node_facts" => {
                let figure = |of: &str, part: &str| r.value(of)[part].as_i64();
                let facts = || Facts {
                    offered: figure("memory", "offered").unwrap_or(0),
                    kept: figure("memory", "kept").unwrap_or(0),
                    group: figure("group", "used").zip(figure("group", "free")),
                    delivers: r.value("delivers").as_array().into_iter().flatten().filter_map(|d| Delivers::from_word(d.as_str()?)).collect(),
                    classes: r.value("classes").as_array().into_iter().flatten().filter_map(|c| Some(c.as_str()?.to_owned())).collect(),
                };
                Moved::Facts(r.id, on.map(|node| (node, facts())))
            }
            "volume" => Moved::Size(r.id, takes(&r, look.is_whole(r.id)?)),
            "volume_node" => {
                let volume = r.target.map(|id| look.object(id)).transpose()?.flatten().map(|x| (x.id, takes(&x, r.text("contents") == "existing" || r.text("state") != "fixed")));
                let aside = matches!(r.text("state"), "aside" | "removing").then(|| (r.text("state") == "aside", r.int("due_ms")));
                Moved::Taken(r.id, on.map(|node| Taken { node, memory: 0, volume, aside }))
            }
            // One that is being stopped takes what its placement did, which has ended.
            "instance" => {
                let placement = parse_id(r.text("placement")).filter(|_| r.text("state") == "stopped");
                let memory = placement.map(|id| look.object(id)).transpose()?.flatten().map_or(0, |p| p.int("charge"));
                Moved::Taken(r.id, on.map(|node| Taken { node, memory, volume: None, aside: None }))
            }
            _ => Moved::Taken(r.id, on.map(|node| Taken { node, memory: r.int("charge"), volume: None, aside: None })),
        }))
    }
}

/// Every node, with what is on it.
#[derive(Default)]
pub(crate) struct Room {
    /// Those that are live, with the memory that each one's object allows.
    nodes: BTreeMap<Id, i64>,
    facts: BTreeMap<Id, Facts>,
    /// The node of each row of facts.
    whose: BTreeMap<Id, Id>,
    taken: BTreeMap<Id, Taken>,
    /// By node.
    sums: BTreeMap<Id, Sum>,
}

/// What the rows on a node take of it together.
#[derive(Clone, Copy, Default)]
struct Sum {
    rows: i64,
    memory: i64,
    volumes: i64,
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

    /// What may still be given to a node. One that has said nothing of itself is given nothing, and
    /// so is one that was removed.
    pub fn of(&self, node: Id) -> Given {
        let (Some(tenths), Some(f)) = (self.nodes.get(&node), self.facts.get(&node)) else { return Given::default() };
        let sum = self.sums.get(&node).copied().unwrap_or_default();
        let volumes = f.group.map_or(0, |(used, free)| group_free(used, free, sum.volumes));
        Given { memory: free(f.offered, f.kept, *tenths, sum.memory), volumes }
    }

    /// What of a node's memory a row takes.
    pub fn charged(&self, row: Id, node: Id) -> i64 {
        self.taken.get(&row).filter(|t| t.node == node).map_or(0, |t| t.memory)
    }

    /// Whether an instance or a volume is on another node that is there, and none is on this one.
    pub fn apart(&self, node: Id) -> bool {
        let has = |sum: &Sum| sum.rows > 0;
        !self.sums.get(&node).is_some_and(has) && self.sums.iter().any(|(id, sum)| has(sum) && self.has(*id))
    }

    /// What a node delivers, and the isolation classes that it runs.
    pub fn can(&self, node: Id) -> (&[Delivers], &[String]) {
        self.facts.get(&node).map_or((&[], &[]), |f| (&f.delivers, &f.classes))
    }

    /// Whether a node is there, and was not removed.
    pub fn has(&self, node: Id) -> bool {
        self.nodes.contains_key(&node)
    }

    /// What is set aside on a node, in the order in which it goes before its time: each one's row, its
    /// volume, and when that time is.
    pub fn aside(&self, node: Id) -> Vec<(Id, Id, i64)> {
        let mut aside: Vec<_> = self.taken.iter().filter(|(_, t)| t.node == node).filter_map(|(id, t)| Some((t.aside?, *id, t.volume?.0))).collect();
        aside.sort_unstable();
        aside.into_iter().map(|((_, due), row, volume)| (row, volume, due)).collect()
    }

    fn sum(&mut self, of: &Taken, sign: i64) {
        let sum = self.sums.entry(of.node).or_default();
        sum.rows += sign;
        sum.memory += sign * of.memory;
        sum.volumes += sign * of.volume.map_or(0, |(_, bytes)| bytes);
    }

    /// Applies what changed as one. Gives what each node it is about could be given, and can: None
    /// for one that was not there, or was apart from the work and is no more.
    pub fn apply(&mut self, moved: Vec<Moved>) -> Vec<(Option<Given>, Given)> {
        let apart = |room: &Room| room.nodes.keys().copied().filter(|node| room.apart(*node)).collect::<BTreeSet<Id>>();
        let were = apart(self);
        let mut before: BTreeMap<Id, Option<Given>> = BTreeMap::new();
        let mut touch = |room: &Room, node: Id| {
            before.entry(node).or_insert_with(|| (room.has(node) && room.facts.contains_key(&node)).then(|| room.of(node)));
        };
        for m in moved {
            match m {
                Moved::Node(id, now) => {
                    touch(self, id);
                    match now {
                        Some(node) => self.nodes.insert(id, node),
                        None => self.nodes.remove(&id),
                    };
                }
                Moved::Facts(row, now) => {
                    if let Some(node) = self.whose.remove(&row) {
                        touch(self, node);
                        self.facts.remove(&node);
                    }
                    if let Some((node, facts)) = now {
                        touch(self, node);
                        self.whose.insert(row, node);
                        self.facts.insert(node, facts);
                    }
                }
                Moved::Taken(id, now) => {
                    if let Some(was) = self.taken.remove(&id) {
                        touch(self, was.node);
                        self.sum(&was, -1);
                    }
                    if let Some(now) = now {
                        touch(self, now.node);
                        self.sum(&now, 1);
                        self.taken.insert(id, now);
                    }
                }
                Moved::Size(volume, bytes) => {
                    let of = self.taken.iter().find(|(_, t)| t.volume.is_some_and(|(id, was)| id == volume && was != bytes)).map(|(id, _)| *id);
                    if let Some((id, mut t)) = of.and_then(|id| self.taken.remove_entry(&id)) {
                        touch(self, t.node);
                        self.sum(&t, -1);
                        t.volume = Some((volume, bytes));
                        self.sum(&t, 1);
                        self.taken.insert(id, t);
                    }
                }
            }
        }
        before.extend(were.difference(&apart(self)).map(|node| (*node, None)));
        before.into_iter().map(|(node, was)| (was, self.of(node))).collect()
    }
}
