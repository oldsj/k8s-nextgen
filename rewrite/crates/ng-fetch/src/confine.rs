//! The system calls that this program keeps, by its step (`ng-confine`). Neither step can mount, trace,
//! make a namespace, load anything into the kernel, or open a socket to a program on this machine.
//!
//! `pull` and `show` ask the network, and can start no program and run no memory they wrote.
//! `build` reads what an image's author wrote, has no socket at all, and starts `mkfs.erofs`, by two of
//! the system's own programs: all three have this list too.

use ng_confine::{Calls, among, is};

/// Files, memory, threads and time: what both steps do.
const BOTH: &[i64] = &[
    // Files, by name and open. Which of them it reaches is its user's and its folder's to say.
    libc::SYS_close,
    libc::SYS_faccessat,
    libc::SYS_faccessat2,
    libc::SYS_fcntl,
    libc::SYS_fdatasync,
    libc::SYS_fstat,
    libc::SYS_fstatfs,
    libc::SYS_fsync,
    libc::SYS_ftruncate,
    libc::SYS_getcwd,
    libc::SYS_getdents64,
    libc::SYS_lseek,
    libc::SYS_newfstatat,
    libc::SYS_openat,
    libc::SYS_pread64,
    libc::SYS_pwrite64,
    libc::SYS_read,
    libc::SYS_readlinkat,
    libc::SYS_readv,
    libc::SYS_renameat,
    libc::SYS_renameat2,
    libc::SYS_statfs,
    libc::SYS_statx,
    libc::SYS_unlinkat,
    libc::SYS_write,
    libc::SYS_writev,
    // Waiting.
    libc::SYS_clock_nanosleep,
    libc::SYS_futex,
    libc::SYS_nanosleep,
    libc::SYS_ppoll,
    libc::SYS_restart_syscall,
    // Time, chance and the machine's name.
    libc::SYS_clock_getres,
    libc::SYS_clock_gettime,
    libc::SYS_getrandom,
    libc::SYS_sysinfo,
    libc::SYS_uname,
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

/// The older names that amd64 has for some of those, which its C library still uses.
#[cfg(target_arch = "x86_64")]
const OLDER: &[i64] = &[
    libc::SYS_access,
    libc::SYS_lstat,
    libc::SYS_open,
    libc::SYS_poll,
    libc::SYS_readlink,
    libc::SYS_rename,
    libc::SYS_stat,
    libc::SYS_time,
    libc::SYS_unlink,
];
#[cfg(not(target_arch = "x86_64"))]
const OLDER: &[i64] = &[];

/// What asks a registry, and the machine's name servers.
pub fn network() -> Calls {
    let sockets = [
        libc::SYS_connect,
        libc::SYS_epoll_create1,
        libc::SYS_epoll_ctl,
        libc::SYS_epoll_pwait,
        #[cfg(target_arch = "x86_64")]
        libc::SYS_epoll_wait,
        libc::SYS_eventfd2,
        libc::SYS_getpeername,
        libc::SYS_getsockname,
        libc::SYS_getsockopt,
        libc::SYS_recvfrom,
        libc::SYS_recvmsg,
        libc::SYS_sendmmsg,
        libc::SYS_sendmsg,
        libc::SYS_sendto,
        libc::SYS_setsockopt,
        libc::SYS_shutdown,
    ];
    let socket = |family, kind| vec![is(0, family), among(1, 0xf, kind)];
    let both = |family| {
        [
            socket(family, libc::SOCK_STREAM),
            socket(family, libc::SOCK_DGRAM),
        ]
    };
    let no_running = || [vec![among(2, libc::PROT_EXEC, 0)]];
    Calls::any(&[BOTH, OLDER, &sockets].concat())
        .when(
            libc::SYS_socket,
            [both(libc::AF_INET), both(libc::AF_INET6)]
                .into_iter()
                .flatten(),
        )
        // The runtime wakes itself through one.
        .when(libc::SYS_socketpair, [vec![is(0, libc::AF_UNIX)]])
        .when(
            libc::SYS_clone,
            [vec![among(0, libc::CLONE_THREAD, libc::CLONE_THREAD)]],
        )
        .when(libc::SYS_mmap, no_running())
        .when(libc::SYS_mprotect, no_running())
        // Whether a socket waits, and how much of an answer is there.
        .when(
            libc::SYS_ioctl,
            [
                vec![is(1, libc::FIONBIO as libc::c_int)],
                vec![is(1, libc::FIONREAD as libc::c_int)],
            ],
        )
        .when(libc::SYS_prctl, [vec![is(0, libc::PR_SET_NAME)]])
}

/// What merges layers, and has `mkfs.erofs` write the image.
pub fn build() -> Calls {
    let programs = [
        // `setpriv` writes its capabilities as they are. There are none, and none can be got.
        libc::SYS_capget,
        libc::SYS_capset,
        libc::SYS_copy_file_range,
        libc::SYS_dup,
        #[cfg(target_arch = "x86_64")]
        libc::SYS_dup2,
        libc::SYS_dup3,
        libc::SYS_execve,
        libc::SYS_fadvise64,
        libc::SYS_fallocate,
        libc::SYS_getegid,
        libc::SYS_geteuid,
        libc::SYS_getgid,
        libc::SYS_getuid,
        libc::SYS_kill,
        libc::SYS_mmap,
        libc::SYS_mprotect,
        libc::SYS_pipe2,
        // Its own limits, on a file's size and on processor time.
        libc::SYS_prlimit64,
        libc::SYS_pwritev,
        // By these a child tells that it could not start its program, over a pair of sockets.
        libc::SYS_recvfrom,
        libc::SYS_sendto,
        libc::SYS_sendfile,
        libc::SYS_set_tid_address,
        libc::SYS_umask,
        libc::SYS_wait4,
        libc::SYS_waitid,
        // Where a program that starts keeps what is each thread's.
        #[cfg(target_arch = "x86_64")]
        libc::SYS_arch_prctl,
    ];
    let namespaces = libc::CLONE_NEWNS
        | libc::CLONE_NEWCGROUP
        | libc::CLONE_NEWUTS
        | libc::CLONE_NEWIPC
        | libc::CLONE_NEWUSER
        | libc::CLONE_NEWPID
        | libc::CLONE_NEWNET;
    let asks = [
        libc::PR_SET_NAME,
        libc::PR_SET_PDEATHSIG,
        // And what `setpriv` asks and sets besides, whatever it was told to do.
        libc::PR_CAPBSET_READ,
        libc::PR_CAP_AMBIENT,
        libc::PR_GET_NO_NEW_PRIVS,
        libc::PR_GET_SECUREBITS,
        libc::PR_SET_KEEPCAPS,
    ];
    Calls::any(&[BOTH, OLDER, &programs].concat())
        .when(libc::SYS_clone, [vec![among(0, namespaces, 0)]])
        .when(libc::SYS_socketpair, [vec![is(0, libc::AF_UNIX)]])
        // Whether a pipe waits.
        .when(libc::SYS_ioctl, [vec![is(1, libc::FIONBIO as libc::c_int)]])
        .when(libc::SYS_prctl, asks.map(|what| vec![is(0, what)]))
}

#[cfg(test)]
mod tests {
    use super::*;
    use seccompiler::apply_filter;
    use std::io::ErrorKind::Unsupported;
    use std::net::{TcpListener, TcpStream, UdpSocket};
    use std::os::unix::net::UnixStream;
    use std::process::Command;

    fn under(calls: Calls, what: impl FnOnce() + Send + 'static) {
        let thread = std::thread::spawn(move || {
            rustix::thread::set_no_new_privs(true).expect("no new privileges");
            apply_filter(&calls.program().expect("a filter")).expect("applied");
            what();
        });
        thread.join().expect("the confined thread");
    }

    #[test]
    fn each_step_keeps_what_it_needs() {
        let listener = TcpListener::bind("127.0.0.1:0").expect("a listener");
        let at = listener.local_addr().expect("its address");
        under(network(), move || {
            TcpStream::connect(at).expect("connects");
            std::fs::read("/etc/passwd").expect("reads a file");
            assert_eq!(
                Command::new("/bin/true")
                    .status()
                    .expect_err("started")
                    .kind(),
                Unsupported
            );
            assert_eq!(
                UnixStream::connect("/run/none").expect_err("asked").kind(),
                Unsupported
            );
            assert_eq!(
                TcpListener::bind("127.0.0.1:0")
                    .expect_err("listens")
                    .kind(),
                Unsupported
            );
        });
        under(build(), move || {
            // With an environment of its own, as `build` starts programs: the standard library has
            // another way for that.
            let mut own = Command::new("setpriv");
            own.args(["--pdeathsig", "KILL", "true"]);
            own.env_clear().env("PATH", "/usr/bin:/bin");
            assert!(own.status().expect("starts a program").success());
            assert_eq!(
                TcpStream::connect(at).expect_err("connected").kind(),
                Unsupported
            );
            assert_eq!(
                UdpSocket::bind("127.0.0.1:0").expect_err("bound").kind(),
                Unsupported
            );
            // Nor has what it starts.
            let shell = Command::new("/bin/bash")
                .args(["-c", "exec 3<>/dev/tcp/127.0.0.1/9"])
                .output()
                .expect("starts a program");
            assert!(
                String::from_utf8_lossy(&shell.stderr).contains("not implemented"),
                "{shell:?}"
            );
        });
    }
}
