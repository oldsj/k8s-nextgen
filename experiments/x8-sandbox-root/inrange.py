#!/usr/bin/env python3
"""inrange.py BASE CMD...: run CMD as uid 0 of a user namespace mapped to BASE..BASE+65535."""
import os, sys

base, cmd = int(sys.argv[1]), sys.argv[2:]
r, w = os.pipe()
r2, w2 = os.pipe()
pid = os.fork()
if pid == 0:
    os.unshare(os.CLONE_NEWUSER)
    os.write(w, b"x")
    os.read(r2, 1)
    os.setgroups([]), os.setresgid(0, 0, 0), os.setresuid(0, 0, 0)
    os.execvp(cmd[0], cmd)
os.read(r, 1)
for f in ("uid_map", "gid_map"):
    with open(f"/proc/{pid}/{f}", "w") as m:
        m.write(f"0 {base} 65536")
os.write(w2, b"x")
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
