#!/usr/bin/env python3
"""procs.py CGROUP [PID...]: what the node sees of one instance, equal processes on one line.

Every process in the instance's cgroup (gVisor's kernel, its gofer, the stubs that run the
application's code), then the PIDs given. Exit 1 if one in the cgroup has uid 0 or group 0 on
the node, an additional group, or a capability that counts on the node.
"""
import collections, os, sys

NAMES = ("CHOWN DAC_OVERRIDE DAC_READ_SEARCH FOWNER FSETID KILL SETGID SETUID SETPCAP LINUX_IMMUTABLE "
         "NET_BIND_SERVICE NET_BROADCAST NET_ADMIN NET_RAW IPC_LOCK IPC_OWNER SYS_MODULE SYS_RAWIO SYS_CHROOT "
         "SYS_PTRACE SYS_PACCT SYS_ADMIN SYS_BOOT SYS_NICE SYS_RESOURCE SYS_TIME SYS_TTY_CONFIG MKNOD LEASE "
         "AUDIT_WRITE AUDIT_CONTROL SETFCAP MAC_OVERRIDE MAC_ADMIN SYSLOG WAKE_ALARM BLOCK_SUSPEND AUDIT_READ "
         "PERFMON BPF CHECKPOINT_RESTORE").split()


def caps(h):
    n = int(h, 16)
    return "all" if n == (1 << 41) - 1 else ",".join(c for i, c in enumerate(NAMES) if n >> i & 1) or "none"


def look(pid):
    s = dict(l.split(":\t", 1) for l in open(f"/proc/{pid}/status").read().splitlines() if ":\t" in l)
    ns = {n: os.readlink(f"/proc/{pid}/ns/{n}") for n in ("user", "net", "mnt", "pid", "cgroup")}
    mine = {n: os.readlink(f"/proc/self/ns/{n}") for n in ns}
    own = [n for n in ns if ns[n] != mine[n]]
    exe = os.path.basename(open(f"/proc/{pid}/cmdline").read().split("\0")[0]) or "[" + s["Name"] + "]"
    groups = s.get("Groups", "").split()
    line = (f"{exe[:18]:<18} uid {'/'.join(sorted(set(s['Uid'].split())))} gid {'/'.join(sorted(set(s['Gid'].split())))} "
            f"groups {groups} no_new_privs {s['NoNewPrivs']} seccomp {s['Seccomp']} own ns {','.join(own) or 'none'} "
            f"eff {caps(s['CapEff'])} bnd {caps(s['CapBnd'])}")
    bad = "0" in s["Uid"].split() + s["Gid"].split() or groups or ("user" not in own and int(s["CapEff"], 16))
    return line, bool(bad)


cg = "/sys/fs/cgroup/" + sys.argv[1].lstrip("/")
pids = [int(p) for d, _, _ in os.walk(cg) for p in open(d + "/cgroup.procs").read().split()]
if not pids:
    sys.exit("no process in " + cg)
seen, bad = collections.Counter(), 0
for p in pids:
    try:
        line, b = look(p)
    except (FileNotFoundError, ProcessLookupError):  # ended meanwhile
        continue
    seen[line] += 1
    bad += b
for line, n in seen.items():
    print(f"{n:>3} x {line}")
for p in sys.argv[2:]:
    print("beside: " + look(int(p))[0])
if bad:
    sys.exit(f"{bad} of {len(pids)} processes have uid 0, group 0, an additional group or a capability on the node")
