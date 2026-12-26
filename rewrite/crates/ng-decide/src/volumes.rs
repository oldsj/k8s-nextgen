//! controller:instances for a volume: what its node says of the data becomes a decision, since a
//! report is held in memory alone. Where a volume is, is decided with the instance that mounts it.
//!
//! **Only a word of the node ends what the store knows of a volume.** A node that is not heard, that
//! leaves the volume out of its report, that is not ready to say, or that failed, has said nothing
//! of the data, and nothing is decided from it.
//!
//! **A node that was removed says nothing any more,** and its machine still has the data. A volume there
//! waits, for as long as it is declared: nothing gives it up or makes an empty one for it. Of one that
//! is deleted, only what the store has of it ends.
//!
//! **The end of a copy that is set aside is decided here,** by the control plane's own clock, and is
//! written before its node is asked: a wrong clock on a node removes nothing.
//!
//! **A restore keeps the copies that it may need.** While a volume of a tenant is being made from a
//! backup or of a copy, no copy in that tenant ends, not that of another volume either: of a set of two,
//! the one that is whole first would lose its copy while the other can still fail, and then nothing brings
//! the application back. And a copy that another volume took the place of does not go for want of room
//! for a day after it was set aside, whatever has its name by then: it may be the only data that is left.
//!
//! **A copy that becomes a volume stays written down until that is made.** Its node has nothing of the
//! copy from the moment that it is the other volume, and may not have said yet that this one is there.

use crate::times::Times;
use alloc::format;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

/// A volume that is fixed on a node.
#[derive(Clone, Debug)]
pub struct View {
    pub name: String,
    /// False once it is deleted, which it stays.
    pub live: bool,
    pub node: String,
    /// That node was removed.
    pub removed: bool,
    /// The store holds that its data is there.
    pub existing: bool,
    pub state: State,
    /// Set aside: when that is over, on the running clock.
    pub due_ms: i64,
    /// How often its data was given up for lost: as it declares now, and as was acted on.
    pub declared: i64,
    pub replaced: i64,
    /// What the node says of it. None: the node is not heard.
    pub said: Option<Said>,
    /// Its volume group has little free ([`scarce`]).
    pub scarce: bool,
    /// Of what is set aside in that group, this is what goes first.
    pub first: bool,
    /// What keeps it beside that ([`kept`]).
    pub kept: Option<Kept>,
    /// Another volume is to become of it, and is not made yet.
    pub becomes: bool,
}

/// What keeps a copy that is set aside.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kept {
    /// A restore in its tenant that is not over, whatever the time and the room.
    Restore,
    /// It is the way back from what replaced it, and does not go for want of room until then.
    Until(i64),
}

/// `restoring`: a volume of the copy's tenant is being made from a backup or of a copy. `replaced`: another
/// volume came in the place of this one, in the entry that ended it.
pub fn kept(due_ms: i64, restoring: bool, replaced: bool, running: i64, times: &Times) -> Option<Kept> {
    if restoring {
        return Some(Kept::Restore);
    }
    let until = due_ms.saturating_sub(times.aside).saturating_add(times.way_back);
    (replaced && running < until).then_some(Kept::Until(until))
}

/// What the store holds of where the data is, as the row's `state` has it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum State {
    Fixed,
    /// Its node has set it aside, for a while and for no one.
    Aside,
    /// That is over, and its node is asked to remove it.
    Removing,
    /// Its data was there, and its node says that it is not.
    Lost,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Said {
    /// Nothing of the data.
    Nothing,
    /// Its data is there.
    Made,
    /// It should be there, and is not.
    Missing,
    Aside,
    /// It is not to be there, and nothing of it is.
    Gone,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Act {
    /// Its data is there: if it is not later, the node makes no empty one in its place.
    Exists,
    Lost,
    /// Its data is there, after it was not or after it was given up: nothing is given up.
    Found,
    /// Its data is given up, and the node makes an empty one.
    Anew,
    /// Its node keeps it until then, for no one.
    Aside { due_ms: i64 },
    Remove,
    /// It is deleted, and nothing of it is on its node, or that node was removed.
    Forget,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Until {
    /// The node is heard, or no longer is.
    Node,
    Time(i64),
    /// What goes first of what is set aside in the group has gone.
    First,
    /// A volume that is being made from a backup or of a copy is whole, or is no more.
    Whole,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Answer {
    Nothing(String),
    /// Ask again when the first of these comes.
    Wait(Vec<Until>, String),
    Do(Act, String),
}

/// Whether a volume group has so little free that copies which are set aside go before their time:
/// under a tenth.
pub fn scarce(used: i64, free: i64) -> bool {
    free < used.saturating_add(free) / 10
}

pub fn decide(v: &View, running: i64, times: &Times) -> Answer {
    match v.said {
        _ if v.removed && v.live => Answer::Nothing(format!("volume {}: its data is on the machine of node {}, which was removed", v.name, v.node)),
        _ if v.removed => Answer::Do(Act::Forget, format!("volume {} is deleted, and node {} was removed: what its machine has of it is left there", v.name, v.node)),
        None => Answer::Wait(vec![Until::Node], format!("volume {}: node {} is not heard", v.name, v.node)),
        Some(said) if v.live => live(v, said),
        Some(said) => deleted(v, said, running, times),
    }
}

fn live(v: &View, said: Said) -> Answer {
    let (name, node) = (&v.name, &v.node);
    match (v.state, said) {
        (State::Lost, Said::Made) => Answer::Do(Act::Found, format!("volume {name}: its data is on {node} again")),
        (State::Lost, Said::Missing) if v.declared > v.replaced => Answer::Do(Act::Anew, format!("volume {name}: its data on {node} was given up for lost")),
        (State::Lost, _) => Answer::Nothing(format!("volume {name}: its data is not on {node}, which should have it")),
        // A number that was acted on once, or that came while the data was there, gives up nothing later.
        (State::Fixed, Said::Made) if v.declared != v.replaced && v.existing => Answer::Do(Act::Found, format!("volume {name}: its data is on {node}, and is not given up")),
        (State::Fixed, Said::Made) if !v.existing => Answer::Do(Act::Exists, format!("volume {name} is made on {node}")),
        (State::Fixed, Said::Missing) if v.existing => Answer::Do(Act::Lost, format!("volume {name}: {node} does not have its data any more")),
        (State::Fixed | State::Aside | State::Removing, _) => Answer::Nothing(format!("volume {name} is on {node}")),
    }
}

fn deleted(v: &View, said: Said, running: i64, times: &Times) -> Answer {
    let (name, node) = (&v.name, &v.node);
    match (v.state, said) {
        (_, Said::Gone) if v.becomes => Answer::Wait(vec![Until::Whole], format!("volume {name} is deleted, and another is to become of what {node} kept of it")),
        (_, Said::Gone) => Answer::Do(Act::Forget, format!("volume {name} is deleted, and {node} has none of it")),
        (State::Aside, Said::Aside) if v.kept == Some(Kept::Restore) => {
            Answer::Wait(vec![Until::Whole], format!("volume {name} is deleted, and {node} keeps it at least until the restore in its tenant is over"))
        }
        (State::Aside, Said::Aside) if v.due_ms <= running => Answer::Do(Act::Remove, format!("volume {name} is deleted, and the time {node} kept it for is over")),
        (State::Aside, Said::Aside) if v.scarce && v.first && v.kept.is_none() => {
            Answer::Do(Act::Remove, format!("volume {name} is deleted, and {node} needs its room before that time"))
        }
        (State::Aside, Said::Aside) => {
            let sooner = v.scarce.then_some(if let Some(Kept::Until(at)) = v.kept { Until::Time(at.min(v.due_ms)) } else { Until::First });
            Answer::Wait(sooner.into_iter().chain([Until::Time(v.due_ms)]).collect(), format!("volume {name} is deleted, and {node} keeps it for a while"))
        }
        // One that is to be removed and is not aside was taken back there, and its time begins again.
        (State::Fixed | State::Lost, Said::Aside) | (State::Removing, Said::Made) => {
            Answer::Do(Act::Aside { due_ms: running.saturating_add(times.aside) }, format!("volume {name} is deleted, and {node} sets it aside for a while"))
        }
        (State::Removing, Said::Aside) => Answer::Nothing(format!("volume {name} is deleted, and {node} is to remove it")),
        (_, Said::Nothing | Said::Made | Said::Missing) => Answer::Nothing(format!("volume {name} is deleted, and {node} has not said that it is set aside or gone")),
    }
}
