//! What a program of ours that reads strangers' bytes gives up before it takes the first one: it will
//! not start as root or with a capability, it cannot get one later, and of the system's calls it keeps
//! those on a list. The list is each program's own.
//!
//! Whoever starts it adds what a process cannot do to itself or should not have to be trusted with: its
//! user, an empty bounding set, which folders it can write, and bounds on memory and processes.
#![forbid(unsafe_code)]

use rustix::process::{DumpableBehavior, set_dumpable_behavior};
use rustix::thread::{capabilities, set_no_new_privs};
use seccompiler::{
    BackendError, BpfProgram, SeccompAction, SeccompCmpArgLen as Len, SeccompCmpOp as Is, SeccompCondition, SeccompFilter, SeccompRule, apply_filter_all_threads,
};
use std::collections::BTreeMap;

/// Refuses to go on with a privilege, and gives up the means to one. The error is in words for a person.
pub fn unprivileged() -> Result<(), String> {
    let words = |what: &'static str| move |e: rustix::io::Errno| format!("{what}: {e}");
    if rustix::process::getuid().is_root() || rustix::process::geteuid().is_root() {
        return Err("it does not run as root: start it as a user of its own".into());
    }
    let caps = capabilities(None).map_err(words("reading its capabilities"))?;
    if !(caps.permitted | caps.effective | caps.inheritable).is_empty() {
        return Err(format!("it does not run with a capability, and was given {:?}", caps.permitted | caps.inheritable));
    }
    set_no_new_privs(true).map_err(words("giving up new privileges"))?;
    // No core file and no reader of its memory among its user's other processes: it holds keys or a password.
    set_dumpable_behavior(DumpableBehavior::NotDumpable).map_err(words("closing its memory to others"))
}

/// One argument of a call: its place, and what it must be in the bits that are looked at. Those are of
/// its lower half, as all that is asked about here is an `int`.
pub struct Argument {
    place: u8,
    bits: u64,
    value: u64,
}

/// The argument at `place` is `value`.
pub fn is(place: u8, value: libc::c_int) -> Argument {
    among(place, -1, value)
}

/// Of the argument at `place`, these bits are as in `value`.
pub fn among(place: u8, bits: libc::c_int, value: libc::c_int) -> Argument {
    Argument { place, bits: u64::from(bits.cast_unsigned()), value: u64::from(value.cast_unsigned()) }
}

/// The calls a program keeps. Any other answers `ENOSYS`, as a kernel without it would, and the C
/// library then takes the older way it has: for a new thread that is `clone`, whose flags a filter can
/// read, where those of `clone3` are out of its sight.
///
/// Or, for a program that is not ours, the calls that are refused to it, with `EPERM`.
pub struct Calls {
    these: BTreeMap<i64, Vec<Vec<Argument>>>,
    refused: bool,
}

/// What a call of amd64's x32 form has in its number beside that of the usual form. The filter sees the
/// same processor for both, so a call is refused under both numbers.
const X32: i64 = 0x4000_0000;

impl Calls {
    /// These, whatever their arguments.
    pub fn any(calls: &[i64]) -> Calls {
        Calls { these: calls.iter().map(|call| (*call, Vec::new())).collect(), refused: false }
    }

    /// All but these.
    pub fn all_but(calls: &[i64]) -> Calls {
        Calls { refused: true, ..Calls::any(calls) }
    }

    /// And this one, when all the arguments of one of `cases` are as they say.
    pub fn when(mut self, call: i64, cases: impl IntoIterator<Item = Vec<Argument>>) -> Calls {
        self.these.entry(call).or_default().extend(cases);
        self
    }

    /// The filter as the kernel takes it. A test puts it on one thread; a program uses `keep`.
    pub fn program(&self) -> Result<BpfProgram, BackendError> {
        let condition = |a: &Argument| SeccompCondition::new(a.place, Len::Dword, Is::MaskedEq(a.bits), a.value);
        let rule = |case: &Vec<Argument>| SeccompRule::new(case.iter().map(condition).collect::<Result<_, _>>()?);
        let rules = |call: i64, cases: &Vec<_>| Ok::<_, BackendError>((call, cases.iter().map(rule).collect::<Result<_, _>>()?));
        let twice = self.refused && std::env::consts::ARCH == "x86_64";
        let numbers = |call: i64| [Some(call), twice.then_some(call | X32)].into_iter().flatten();
        let calls = self.these.iter().flat_map(|(call, cases)| numbers(*call).map(move |n| rules(n, cases))).collect::<Result<_, _>>()?;
        let refuse = |errno: libc::c_int| SeccompAction::Errno(errno.cast_unsigned());
        let (others, these) = if self.refused { (SeccompAction::Allow, refuse(libc::EPERM)) } else { (refuse(libc::ENOSYS), SeccompAction::Allow) };
        SeccompFilter::new(calls, others, these, std::env::consts::ARCH.try_into()?)?.try_into()
    }

    /// From here on this process has the calls that this says, in every thread, since an allocator may have
    /// started one of its own; and so has each program that it starts.
    pub fn keep(&self) -> Result<(), String> {
        let program = self.program().map_err(|e| e.to_string());
        program.and_then(|p| apply_filter_all_threads(&p).map_err(|e| e.to_string())).map_err(|e| format!("the system-call filter: {e}"))
    }
}
