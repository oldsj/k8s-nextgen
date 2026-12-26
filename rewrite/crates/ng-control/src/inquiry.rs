//! What a person asks: the controllers' own functions, asked now or as if something were so, and
//! what nodes say beside what the store has. It has one read of the store, one reading of the
//! clock and one copy of what was told, so two answers differ only by what is supposed. Nothing is
//! written, and no budget is spent.

use crate::paths::Declared;
use crate::room::Room;
use crate::runtime::{Asked, Control, Says};
use crate::told::{Heard, Heardsay};
use crate::view::{Shared, World, invoke};
use crate::{Answer, LeftOut, Look, NodeState, Now, Suppose, Times};
use ng_admission::{actor_name, ended};
use ng_kinds::ANY_KIND;
use ng_model::{Id, Index};
use ng_nodeproto::bounded::Detail;
use ng_nodeproto::v1::{ExecId, ExecState, VolumePhase};
use std::cell::{OnceCell, RefCell};
use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

/// For which of the two a controller is asked.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Side {
    Now,
    /// As it would be if what was supposed were so.
    Then,
}

/// The last decision of a controller that a live row still shows.
#[derive(Clone, Debug)]
pub struct Last {
    pub index: Index,
    /// By the wall clock.
    pub at: i64,
    pub reason: String,
}

pub struct Inquiry<'a> {
    control: &'a Control,
    look: &'a Look<'a>,
    now: Now,
    says: Heardsay,
    then: Option<Heardsay>,
    left_out: BTreeMap<Id, Vec<LeftOut>>,
    /// Read when a controller is asked first.
    room: OnceCell<Arc<Room>>,
    declared: Vec<Arc<Declared>>,
    shared: RefCell<Shared>,
}

impl<'a> Inquiry<'a> {
    pub(crate) fn new(control: &'a Control, look: &'a Look<'a>, now: Now, says: Heardsay, left_out: BTreeMap<Id, Vec<LeftOut>>, suppose: Option<Suppose>) -> Result<Inquiry<'a>, String> {
        let then = suppose.map(|s| {
            let mut then = says.clone();
            then.suppose(s, now.wall, now.running, control.times().silent_after);
            then
        });
        Ok(Inquiry { control, look, now, says, then, left_out, room: OnceCell::new(), declared: look.declarations()?, shared: RefCell::default() })
    }

    pub fn look(&self) -> &Look<'a> {
        self.look
    }

    pub fn now(&self) -> Now {
        self.now
    }

    /// The lengths of time that controllers decide by.
    pub fn times(&self) -> &Times {
        self.control.times()
    }

    /// What every controller that acts on an object says of it. The identities in an answer are
    /// the same for every such inquiry. What failed when the runtime asked last is told, for now,
    /// until it is asked again and does not.
    pub fn asked(&self, object: Id, side: Side) -> Result<Vec<Asked>, String> {
        let Some(row) = self.look.get(object)? else { return Ok(Vec::new()) };
        // No declaration names a tenant's own kind, but by naming all.
        let kind = self.look.kind_named(row.kind)?.unwrap_or_default();
        let says = match side {
            Side::Now => &self.says,
            Side::Then => self.then.as_ref().unwrap_or(&self.says),
        };
        let room = match self.room.get() {
            Some(room) => room,
            None => {
                let read = self.control.room(self.look)?;
                self.room.get_or_init(|| read)
            }
        };
        let world = World { says, room, now: self.now, times: self.control.times(), started: self.control.started() };
        let mut seed = object;
        seed.0[14] ^= 0xff;
        let one = |d: &Arc<Declared>| {
            let says = match (self.control.of(object, &d.of.name), side) {
                (None, _) => Says::NotBuilt,
                (Some((_, _, Some(why))), Side::Now) => Says::Failed(why),
                (Some((ask, controller, _)), _) => match invoke(self.look, controller, d, &row, &world, &self.shared, seed) {
                    Ok(Answer::Write(w)) => match self.control.held(ask, d, self.now.running) {
                        Some((until, budget, refill_ms)) => Says::Held { until, budget, refill_ms, decision: w },
                        None => Says::Answer(Answer::Write(w)),
                    },
                    Ok(answer) => Says::Answer(answer),
                    // No fault of the controller: this whole question is to be asked again.
                    Err(why) if ended(&why) => return Err(why),
                    Err(why) => Says::Failed(why),
                },
            };
            Ok(Asked { controller: d.of.name.clone(), says })
        };
        self.declared.iter().filter(|d| d.of.acts_on_kind(&kind, row.class)).map(one).collect()
    }

    /// The objects whose controllers go by what nodes say, in every tenant, as far as this release
    /// has those controllers.
    pub fn rest_on_nodes(&self) -> Result<Vec<Id>, String> {
        let by_nodes = |d: &&Arc<Declared>| (d.observes_nodes() || d.observes_instances() || d.observes_volumes()) && self.control.of(self.look.root, &d.of.name).is_some();
        let kinds: BTreeSet<&str> = self.declared.iter().filter(by_nodes).flat_map(|d| &d.of.acts_on).map(String::as_str).filter(|k| *k != ANY_KIND).collect();
        let mut out = Vec::new();
        for kind in kinds {
            out.extend(self.look.everywhere(kind)?.iter().map(|row| row.id));
        }
        Ok(out)
    }

    /// The last decision about an object of each controller, by its name.
    pub fn last(&self, object: Id) -> Result<BTreeMap<String, Last>, String> {
        // Only its writer changes a decision. An object may have thousands, of runs that are long over.
        let mut newest: BTreeMap<Id, Index> = BTreeMap::new();
        for row in self.look.about(object)? {
            newest.entry(row.writer).and_modify(|at| *at = row.index.max(*at)).or_insert(row.index);
        }
        let mut out = BTreeMap::new();
        for index in newest.into_values() {
            let Some(w) = self.look.written(index)? else { continue };
            if let (Some(d), Some(reason)) = (self.declared.iter().find(|d| actor_name(&d.of.name) == w.by), w.reason) {
                out.insert(d.of.name.clone(), Last { index, at: w.wall, reason });
            }
        }
        Ok(out)
    }

    pub fn state(&self, node: Id) -> Result<NodeState, String> {
        Ok(if self.look.is_live(node)? { self.says.state(node) } else { NodeState::Gone })
    }

    /// What a node says. None: it is not heard, or was removed, and one that was is not believed.
    fn heard(&self, node: Id) -> Result<Option<&Heard>, String> {
        let Some(heard) = self.says.heard(node) else { return Ok(None) };
        Ok(self.look.is_live(node)?.then_some(heard))
    }

    /// The executions of an instance, as its node has them now. None: the node is not heard.
    pub fn executions(&self, node: Id, instance: Id) -> Result<Option<Vec<ExecState>>, String> {
        Ok(self.heard(node)?.map(|h| h.executions(instance, self.now.running)))
    }

    /// The last execution of a generation of an instance that has ended on a node, or of the newest
    /// that has. It is known since the control plane started, and of the last few.
    pub fn past(&self, node: Id, instance: Id, generation: Option<u64>) -> Option<(u64, ExecId)> {
        self.says.past(node, instance).iter().rfind(|(g, _)| generation.is_none_or(|want| want == *g)).copied()
    }

    /// What a node says of a volume's data now. None: it says nothing of it, or is not heard.
    pub fn data(&self, node: Id, volume: Id) -> Result<Option<&VolumePhase>, String> {
        Ok(self.heard(node)?.and_then(|h| h.report.volumes.iter().find(|v| v.volume == volume)).map(|v| &v.phase))
    }

    /// What a node said beside why a volume was not backed up in a run. It is known since the control
    /// plane started, and is for who reads the root.
    pub fn beside(&self, node: Id, run: Id, volume: Id) -> Option<&Detail> {
        self.says.beside(node, run, volume)
    }

    /// Whether an ask for a backup is held now.
    pub fn holds_ask(&self, id: Id) -> bool {
        self.says.asks(self.now.running).any(|a| a.id == id)
    }

    /// The items about an object that could not be put in a node's set, each with that node.
    pub fn left_out(&self, object: Id) -> impl Iterator<Item = (Id, &LeftOut)> {
        self.left_out.iter().flat_map(|(node, items)| items.iter().map(|i| (*node, i))).filter(move |(_, i)| i.object == object)
    }
}
