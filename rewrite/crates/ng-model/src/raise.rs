//! Which release this is, which bundle a machine's programs came in, and what a raise that is open
//! says of itself on the machine's disk (ADR 0020). The programs of two bundles read these, so a name
//! that is written here once stays, and a field that is not known is passed over.

use serde::{Deserialize, Serialize};

/// The release of this build: the cluster version its store is brought to, and the one its programs
/// say they are of. The feature `next-release` makes the one after it, for the scripts that raise.
pub const RELEASE: u32 = if cfg!(feature = "next-release") { 2 } else { 1 };
/// The oldest release that this one goes on from: that of a store it opens, and of a node it takes.
pub const OLDEST: u32 = if RELEASE > 1 { RELEASE - 1 } else { 1 };

/// The file of a bundle, beside its programs, that says which it is.
pub const BUNDLE: &str = "BUNDLE";

/// What [`BUNDLE`] holds, as JSON.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Bundle {
    /// One higher with each bundle that is released.
    pub bundle: u32,
    pub release: u32,
    /// The versions of the node protocol that its programs speak.
    pub protocols: Vec<u32>,
    /// `amd64` or `arm64`.
    pub arch: String,
    /// The name of its runtime: `runsc`, its helpers and `ng-super`, by what is in them.
    pub runtime: String,
    pub commit: String,
}

/// How far a raise is. Each is on the disk before anything of it is done.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Step {
    /// Nothing was changed but the new bundle's own folders.
    Look,
    /// The control plane is being stopped.
    Stopped,
    /// The store and the secrets are being copied.
    Copied,
    /// The new control plane judges a copy.
    Judged,
    /// The new control plane starts, with its door closed.
    Started,
    /// The copy is being put back.
    Back,
    /// All is as it was, but that the earlier control plane may not run yet.
    Returned,
    /// The new control plane has the word to open its door. There is no way back from here on.
    Opened,
    /// The node goes over.
    Node,
    /// What runs on another runtime is started again on this one.
    Renewed,
}

/// The file of a raise that is open. `ngd` reads it beside its store's folder.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Raise {
    /// Of this raise and no other, one to the same bundle either.
    pub id: String,
    /// The bundle of the control plane, or of the node on a machine with no control plane.
    pub from: u32,
    /// The bundle of the node, which an earlier raise may have left behind.
    pub node: u32,
    pub to: u32,
    pub step: Step,
    /// The runtimes of both, which stay.
    pub runtimes: Vec<String>,
    /// Whether this raise put the new one there.
    pub new_runtime: bool,
    /// It goes on though what is installed did not answer.
    pub mend: bool,
    /// The bundle was taken with no signature.
    pub unsigned: bool,
    /// What runs stays on its runtime.
    pub stay: bool,
}

/// What a control plane may do at its start.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Door {
    Open,
    /// It opens the store and shows that it can serve, and takes nothing from anyone.
    Closed,
    /// It does not touch the store.
    Shut,
}

impl Raise {
    /// `own`: the bundle of the control plane that asks. `marked`: a control plane has written into
    /// the store that it opened its door in this raise.
    ///
    /// What a person was told is done is never undone because of these three: the copy is good for as
    /// long as nobody but the new control plane, closed, has had the store since it was made; the
    /// earlier one cannot have it from [`Step::Started`] until the copy is back; and once the mark is
    /// there, nobody puts the copy back.
    pub fn door(&self, own: u32, marked: bool) -> Door {
        match self.step {
            Step::Look | Step::Stopped | Step::Copied | Step::Judged => Door::Open,
            Step::Started if own != self.to => Door::Shut,
            Step::Started if marked => Door::Open,
            Step::Started => Door::Closed,
            Step::Back => Door::Shut,
            Step::Returned if own == self.from => Door::Open,
            Step::Returned => Door::Shut,
            Step::Opened | Step::Node | Step::Renewed => Door::Open,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn nobody_takes_a_write_that_the_way_back_would_undo() {
        let at = |step, own, marked| Raise { id: String::new(), from: 1, node: 1, to: 2, step, runtimes: vec![], new_runtime: false, mend: false, unsigned: false, stay: false }.door(own, marked);
        // Before the copy counts, the earlier one serves as ever: whoever goes on makes a new copy.
        for step in [Step::Look, Step::Stopped, Step::Copied, Step::Judged] {
            assert_eq!(at(step, 1, false), Door::Open);
        }
        // From here on the copy may be put back.
        assert_eq!((at(Step::Started, 1, false), at(Step::Started, 2, false)), (Door::Shut, Door::Closed));
        assert_eq!(at(Step::Started, 2, true), Door::Open, "its word in the store outlives whoever raised it");
        for (own, marked) in [(1, false), (2, false), (1, true), (2, true)] {
            assert_eq!(at(Step::Back, own, marked), Door::Shut);
        }
        assert_eq!((at(Step::Returned, 1, false), at(Step::Returned, 2, false)), (Door::Open, Door::Shut));
        assert_eq!(at(Step::Opened, 2, false), Door::Open);
    }
}
