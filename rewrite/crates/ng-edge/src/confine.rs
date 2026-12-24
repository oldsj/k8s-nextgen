//! What this process gives up before it takes a byte from anyone.
//!
//! The gateway faces the internet and holds certificate keys, the relay has the connections of every
//! tenant on the node, and the resolver reads what any instance and any name server writes. So each
//! holds nothing else (`ng-confine`): no privilege, and of the system's calls those a server on sockets
//! it was given needs. It cannot open a file, start a program, take memory it could run, or make a
//! socket but to the agent and to those it asks: the gateway an instance, the relay an application on
//! IPv4, the resolver a name server.

use ng_confine::{Calls, among, is};
use rustix::process::{Resource, getrlimit, setrlimit};

/// Whom it asks, which is the sockets it may make beside those to the agent.
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Asks {
    /// Instances, over streams, at their own addresses. A port on IPv4 alone is asked there too.
    Instances,
    /// Applications that listen on IPv4 alone, over streams.
    Applications,
    /// Name servers, over both families, with datagrams first.
    Servers,
}

/// Confines the process, before it does anything else. `files`: how many it must be able to hold
/// open. The error is in words for a person.
pub fn confine(files: u64, asks: Asks) -> Result<(), String> {
    ng_confine::unprivileged()?;
    let mut limit = getrlimit(Resource::Nofile);
    if limit.maximum.is_some_and(|most| most < files) {
        return Err(format!("it may hold {} files open and needs {files}: raise LimitNOFILE", limit.maximum.unwrap_or(0)));
    }
    limit.current = limit.maximum;
    setrlimit(Resource::Nofile, limit).map_err(|e| format!("raising its limit on open files: {e}"))?;
    calls(asks).keep()
}

fn calls(asks: Asks) -> Calls {
    let mut any = vec![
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
    ];
    let socket = |family, kind| vec![is(0, family), among(1, 0xf, kind)];
    let (four, six) = (libc::AF_INET, libc::AF_INET6);
    let mut sockets = vec![socket(libc::AF_UNIX, libc::SOCK_STREAM)];
    match asks {
        Asks::Instances => sockets.push(socket(six, libc::SOCK_STREAM)),
        Asks::Applications => sockets.push(socket(four, libc::SOCK_STREAM)),
        Asks::Servers => {
            sockets.extend([four, six].into_iter().flat_map(|f| [socket(f, libc::SOCK_STREAM), socket(f, libc::SOCK_DGRAM)]));
            // A datagram socket is given its port by this.
            any.push(libc::SYS_bind);
        }
    }
    let no_running = || [vec![among(2, libc::PROT_EXEC, 0)]];
    Calls::any(&any)
        .when(libc::SYS_socket, sockets)
        .when(libc::SYS_socketpair, [vec![is(0, libc::AF_UNIX)]])
        .when(libc::SYS_clone, [vec![among(0, libc::CLONE_THREAD, libc::CLONE_THREAD)]])
        .when(libc::SYS_mmap, no_running())
        .when(libc::SYS_mprotect, no_running())
        // Whether a socket waits, as the standard library sets it; and a thread's name.
        .when(libc::SYS_ioctl, [vec![is(1, libc::FIONBIO as libc::c_int)]])
        .when(libc::SYS_prctl, [vec![is(0, libc::PR_SET_NAME)]])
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
        let on_ipv4 = TcpListener::bind("127.0.0.1:0").expect("a listener");
        let at_ipv4 = on_ipv4.local_addr().expect("its address");
        let done = std::thread::spawn(move || {
            rustix::thread::set_no_new_privs(true).expect("no new privileges");
            apply_filter(&calls(Asks::Instances).program().expect("a filter")).expect("applied");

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
            gone("listens", TcpListener::bind("[::1]:0").expect_err("bound"));
            gone("asks an application itself", TcpStream::connect(at_ipv4).expect_err("connected"));
        });
        done.join().expect("the confined thread");

        let relay = std::thread::spawn(move || {
            rustix::thread::set_no_new_privs(true).expect("no new privileges");
            apply_filter(&calls(Asks::Applications).program().expect("a filter")).expect("applied");
            let _to = TcpStream::connect(at_ipv4).expect("connects");
            let other = TcpStream::connect(at).expect_err("connected");
            assert_eq!(other.kind(), ErrorKind::Unsupported, "asks an instance at its own address: {other}");
        });
        relay.join().expect("the relay's thread");
    }
}
