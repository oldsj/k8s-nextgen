//! controller:instances for a volume: what its node says of the data becomes a decision, since a
//! report is held in memory alone. Where a volume is, is decided with the instance that mounts it.

use alloc::format;
use alloc::string::String;

/// A volume that is fixed on a node.
#[derive(Clone, Debug)]
pub struct View {
    pub name: String,
    /// False once it is deleted.
    pub live: bool,
    pub node: String,
    /// The store holds that its data is there.
    pub existing: bool,
    /// The store holds that its node set it aside.
    pub aside: bool,
    /// What the node says of it. None: the node is not heard.
    pub said: Option<Said>,
    /// The node has applied what the store asked of it when the volume was last written.
    pub current: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Said {
    /// Nothing, or that it could not be made.
    Nothing,
    /// Its data is there.
    Made,
    Aside,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Act {
    /// Its data is there: if it is not later, the node makes no empty one in its place.
    Exists,
    /// Its node keeps it for a while, for no one.
    Aside,
    /// It is deleted, and nothing of it is on its node.
    Forget,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Until {
    /// The node is heard, or no longer is.
    Node,
    /// The node has applied that the volume is deleted.
    Applied,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Answer {
    Nothing(String),
    Wait(Until, String),
    Do(Act, String),
}

pub fn decide(v: &View) -> Answer {
    let Some(said) = v.said else {
        return Answer::Wait(Until::Node, format!("volume {}: node {} is not heard", v.name, v.node));
    };
    match said {
        Said::Nothing if v.aside => Answer::Do(Act::Forget, format!("volume {} is deleted, and {} keeps it no longer", v.name, v.node)),
        Said::Made | Said::Aside if v.aside => Answer::Nothing(format!("volume {} is deleted, and {} keeps it for a while", v.name, v.node)),
        // Of a deleted one too: if it is not later, nobody is told that it was made and is gone.
        Said::Made if !v.existing => Answer::Do(Act::Exists, format!("volume {} is made on {}", v.name, v.node)),
        Said::Nothing | Said::Made if v.live => Answer::Nothing(format!("volume {} is on {}", v.name, v.node)),
        Said::Aside if v.live => Answer::Nothing(format!("volume {}: {} has set it aside, and it is not deleted", v.name, v.node)),
        Said::Aside => Answer::Do(Act::Aside, format!("volume {} is deleted, and {} has set it aside", v.name, v.node)),
        Said::Nothing if !v.current => Answer::Wait(Until::Applied, format!("volume {} is deleted, and {} is not told yet", v.name, v.node)),
        Said::Nothing => Answer::Do(Act::Forget, format!("volume {} is deleted, and {} has none of it", v.name, v.node)),
        Said::Made => Answer::Nothing(format!("volume {} is deleted, and {} still has it", v.name, v.node)),
    }
}
