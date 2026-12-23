//! What this process gives up before it takes a byte from anyone.
//!
//! The gateway faces the internet and holds certificate keys, and the resolver reads what any
//! instance and any name server writes. So each holds nothing else: it will not start as root or with
//! a capability, it cannot get one later, and of the system's calls it keeps those a server on sockets
//! it was given needs. It cannot open a file, start a program, take memory it could run, or make a
//! socket but to the agent and to those it asks: the gateway an instance, the resolver a name server.
//!
//! The agent, which starts them, adds what a process cannot do to itself or should not have to be
//! trusted with: its user, an empty bounding set, no folder it can write, and bounds on memory and
//! processes.

use rustix::process::{DumpableBehavior, Resource, getrlimit, set_dumpable_behavior, setrlimit};
use rustix::thread::{capabilities, set_no_new_privs};
use seccompiler::{
    BpfProgram, SeccompAction, SeccompCmpArgLen as Len, SeccompCmpOp as Is, SeccompCondition as Argument, SeccompFilter,
    SeccompRule, apply_filter_all_threads,
};
use std::collections::BTreeMap;

fn words(what: &'static str) -> impl Fn(rustix::io::Errno) -> String {
    move |e| format!("{what}: {e}")
}

/// Whom it asks, which is the sockets it may make beside those to the agent.
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Asks {
    /// Instances, over IPv6 streams.
    Instances,
    /// Name servers, over both families, with datagrams first.
    Servers,
}

/// Confines the process, before it does anything else. `files`: how many it must be able to hold
/// open. The error is in words for a person.
pub fn confine(files: u64, asks: Asks) -> Result<(), String> {
    if rustix::process::getuid().is_root() || rustix::process::geteuid().is_root() {
        return Err("it does not run as root: start it as a user of its own".into());
    }
    let caps = capabilities(None).map_err(words("reading its capabilities"))?;
    if !(caps.permitted | caps.effective | caps.inheritable).is_empty() {
        return Err(format!("it does not run with a capability, and was given {:?}", caps.permitted | caps.inheritable));
    }
    set_no_new_privs(true).map_err(words("giving up new privileges"))?;
    // No core file and no reader of its memory among its user's other processes: it holds keys.
    set_dumpable_behavior(DumpableBehavior::NotDumpable).map_err(words("closing its memory to others"))?;

    let mut limit = getrlimit(Resource::Nofile);
    if limit.maximum.is_some_and(|most| most < files) {
        return Err(format!("it may hold {} files open and needs {files}: raise LimitNOFILE", limit.maximum.unwrap_or(0)));
    }
    limit.current = limit.maximum;
    setrlimit(Resource::Nofile, limit).map_err(words("raising its limit on open files"))?;

    let program = filter(asks).map_err(|e| format!("the system-call filter: {e}"))?;
    // Every thread: the allocator started one of its own before this.
    apply_filter_all_threads(&program).map_err(|e| format!("the system-call filter: {e}"))
}

/// The calls it keeps. Any other answers `ENOSYS`, as a kernel without it would, and the C
/// library then takes the older way it has: for a new thread that is `clone`, whose flags a
/// filter can read, where those of `clone3` are out of its sight.
fn filter(asks: Asks) -> Result<BpfProgram, seccompiler::BackendError> {
    let argument = |n: u8, op: Is, value: libc::c_int| Argument::new(n, Len::Dword, op, u64::from(value.cast_unsigned()));
    let one = |c: Vec<Argument>| SeccompRule::new(c).map(|r| vec![r]);
    let no_running = |n: u8| {
        Ok::<_, seccompiler::BackendError>(vec![SeccompRule::new(vec![argument(n, Is::MaskedEq(libc::PROT_EXEC as u64), 0)?])?])
    };

    let mut calls: BTreeMap<i64, Vec<SeccompRule>> = [
        // Sockets it has.
        libc::SYS_accept4,
        libc::SYS_connect,
        libc::SYS_getpeername,
        libc::SYS_getsockname,
        libc::SYS_getsockopt,
        libc::SYS_recvfrom,
        libc::SYS_recvmsg,
        libc::SYS_sendmsg,
        libc::SYS_sendto,
        libc::SYS_setsockopt,
        libc::SYS_shutdown,
        // Files it has open.
        libc::SYS_close,
        libc::SYS_fcntl,
        libc::SYS_read,
        libc::SYS_readv,
        libc::SYS_write,
        libc::SYS_writev,
        // Waiting.
        libc::SYS_clock_nanosleep,
        libc::SYS_epoll_create1,
        libc::SYS_epoll_ctl,
        libc::SYS_epoll_pwait,
        #[cfg(target_arch = "x86_64")]
        libc::SYS_epoll_wait,
        libc::SYS_eventfd2,
        libc::SYS_futex,
        libc::SYS_nanosleep,
        #[cfg(target_arch = "x86_64")]
        libc::SYS_poll,
        libc::SYS_ppoll,
        libc::SYS_restart_syscall,
        // Time and chance.
        libc::SYS_clock_gettime,
        libc::SYS_getrandom,
        // Memory.
        libc::SYS_brk,
        libc::SYS_madvise,
        libc::SYS_mremap,
        libc::SYS_munmap,
        // Its own threads, signals and end.
        libc::SYS_exit,
        libc::SYS_exit_group,
        libc::SYS_getpid,
        libc::SYS_gettid,
        libc::SYS_rseq,
        libc::SYS_rt_sigaction,
        libc::SYS_rt_sigprocmask,
        libc::SYS_rt_sigreturn,
        libc::SYS_sched_getaffinity,
        libc::SYS_sched_yield,
        libc::SYS_set_robust_list,
        libc::SYS_sigaltstack,
    ]
    .into_iter()
    .map(|call| (call, Vec::new()))
    .collect();

    let socket = |family, kind| SeccompRule::new(vec![argument(0, Is::Eq, family)?, argument(1, Is::MaskedEq(0xf), kind)?]);
    let mut sockets = vec![socket(libc::AF_INET6, libc::SOCK_STREAM)?, socket(libc::AF_UNIX, libc::SOCK_STREAM)?];
    if asks == Asks::Servers {
        sockets.extend([socket(libc::AF_INET, libc::SOCK_STREAM)?, socket(libc::AF_INET, libc::SOCK_DGRAM)?, socket(libc::AF_INET6, libc::SOCK_DGRAM)?]);
        // A datagram socket is given its port by this.
        calls.insert(libc::SYS_bind, Vec::new());
    }
    calls.insert(libc::SYS_socket, sockets);
    calls.insert(libc::SYS_socketpair, one(vec![argument(0, Is::Eq, libc::AF_UNIX)?])?);
    calls.insert(libc::SYS_clone, one(vec![argument(0, Is::MaskedEq(libc::CLONE_THREAD as u64), libc::CLONE_THREAD)?])?);
    calls.insert(libc::SYS_mmap, no_running(2)?);
    calls.insert(libc::SYS_mprotect, no_running(2)?);
    // Whether a socket waits, as the standard library sets it; and a thread's name.
    calls.insert(libc::SYS_ioctl, one(vec![argument(1, Is::Eq, libc::FIONBIO as libc::c_int)?])?);
    calls.insert(libc::SYS_prctl, one(vec![argument(0, Is::Eq, libc::PR_SET_NAME)?])?);

    let refused = SeccompAction::Errno(libc::ENOSYS.cast_unsigned());
    SeccompFilter::new(calls, refused, SeccompAction::Allow, std::env::consts::ARCH.try_into()?)?.try_into()
}

#[cfg(test)]
mod tests {
    use super::*;
    use seccompiler::apply_filter;
    use std::io::ErrorKind;
    use std::net::{TcpListener, TcpStream, UdpSocket};
    use std::os::unix::net::UnixStream;

    #[test]
    fn a_confined_thread_keeps_its_sockets_and_nothing_else() {
        // Made before, as the agent makes the gateway's.
        let listener = TcpListener::bind("[::1]:0").expect("a listener");
        let at = listener.local_addr().expect("its address");
        let done = std::thread::spawn(move || {
            set_no_new_privs(true).expect("no new privileges");
            apply_filter(&filter(Asks::Instances).expect("a filter")).expect("applied");

            // What it does all day.
            let _to = TcpStream::connect(at).expect("connects");
            listener.accept().expect("accepts").0.set_nonblocking(true).expect("does not wait");
            UnixStream::pair().expect("a pair");
            std::thread::spawn(|| vec![0_u8; 1 << 20]).join().expect("a thread, and memory");

            // What it must not do, each by a way that works before the filter.
            let gone = |what: &str, e: std::io::Error| assert_eq!(e.kind(), ErrorKind::Unsupported, "{what}: {e}");
            gone("reads a file", std::fs::File::open("/dev/null").expect_err("opened"));
            gone("makes a folder", std::fs::create_dir("/tmp/ng-edge-made").expect_err("made"));
            gone("starts a program", std::process::Command::new("/bin/true").spawn().expect_err("started"));
            gone("sends datagrams", UdpSocket::bind("[::1]:0").expect_err("bound"));
            gone("dials IPv4", TcpStream::connect("127.0.0.1:9").expect_err("dialed"));
            gone("listens", TcpListener::bind("[::1]:0").expect_err("bound"));
        });
        done.join().expect("the confined thread");
    }
}
