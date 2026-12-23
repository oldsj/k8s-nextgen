//! TypeScript to a changeset (ADR 0016).
//!
//! [`evaluate`] runs a source file in a child process, this same program started again with an
//! empty environment, and gives the objects it declares with the place of each, or refusals.
//! The child ([`child`]) strips the types in place and runs the result in QuickJS. It opens no
//! file: it asks for each import over its pipe, and the parent reads it, in the entry file's
//! folder and nowhere else (`folder.rs`). Before it is given a byte of the source it gives up
//! opening files and sockets, writing files and starting processes (`child.rs`).
//!
//! The tool judges four things: whether the file parses and runs, what it imports, whether an
//! object is declared twice, and whether a reference is a handle of the right kind. Every other
//! check is the control plane's, and [`Source::place`] says where in the file its answer is
//! about.
//!
//! One file gives one changeset: no clock, no randomness, no locale, and a limit in steps of the
//! engine. What can still differ between machines ends in a refusal and not in another
//! changeset, but for one case: a file that catches its own stack overflow or its own lack of
//! memory can count how far it got.
//!
//! # What the child can still reach after a fault of the engine
//!
//! The limits are no sandbox against a fault of QuickJS itself. A file that takes the engine
//! over runs as the person, with its three pipes and what needs no file descriptor: it may name, move and remove
//! the person's files, change their modes, signal their processes, and start a program that
//! needs no descriptor either. It cannot open, read or write a file, or connect, and it holds no
//! token, no environment and no descriptor that was open around the command. For root the limits hold too, but root may raise them again. On a
//! system other than Linux there is also no limit on address space, no bar on new rights and no
//! guard of its memory. Landlock would close the file part; it needs `unsafe` code or one more
//! crate, and is not there.
#![forbid(unsafe_code)]

mod child;
mod declarations;
mod engine;
mod folder;
mod lower;
mod parent;
mod refusal;
mod strip;

pub use child::child;
pub use declarations::declarations;
pub use parent::{Source, evaluate};
pub use refusal::{Position, Refusal, printable};

/// The argument that makes this program the evaluating child.
pub const CHILD: &str = "evaluate-child";

/// The budget of one evaluation. A changeset holds 1,000 changes and an entry 8 MiB, which are
/// the control plane's own limits.
mod limits {
    use std::time::Duration;

    pub const FILES: usize = 1000;
    pub const FILE_BYTES: u64 = 1 << 20;
    pub const READ_BYTES: u64 = 16 << 20;
    /// The engine calls back each time it has counted this many of its steps: a call, or a turn
    /// of a loop.
    pub const STEPS_A_TICK: u64 = 10_000;
    pub const STEPS: u64 = 50_000_000;
    pub const MEMORY: usize = 256 << 20;
    /// Of the engine's own stack: some thousands of calls deep.
    pub const STACK: usize = 4 << 20;
    /// The guard behind the steps, for one built-in call that never ends.
    pub const TIME: Duration = Duration::from_secs(10);
    pub const OBJECTS: usize = 1000;
    pub const BYTES: usize = 8 << 20;
}
