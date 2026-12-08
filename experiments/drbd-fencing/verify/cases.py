#!/usr/bin/env python3
"""cases.py NAME [REPEATS]: reruns the note's key cases (and the break cases) as timed step lists.
Every step is scheduled inside the VMs at an absolute time before the run starts (v-at.py), because Lima's
user-mode forwarder can stall SSH into a node while it is partitioned. Each run: reset to "VM 1 sole primary, all
UpToDate", writer on P, steps, heal, resync, verify (every acknowledged block read back with O_DIRECT from both
backing disks, SHA-256 of both data areas, split-brain lines in the kernel log)."""
import os, shlex, subprocess, sys, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__))); from vlib import *
CTL = lambda *a: subprocess.run(["python3", os.path.join(HERE, "vctl.py")] + [str(x) for x in a])
P, R, W = 1, 2, 3

def snapcmd(res, label):
    return (f"(echo == $(hostname) $(date +%s.%N); timeout 5 drbdadm status {res} 2>&1; echo gi: $(timeout 5 drbdadm get-gi {res} 2>&1)) "
            f"> /var/tmp/vsnap-{label}.txt 2>&1")

def run_steps(name, res, steps, wsleep=0.01, heal_at=None, after_heal=(), lead=4):
    ok, s = reset(res)
    if not ok: print("RESET FAILED", sanitize(s)); return None
    k = 1
    while os.path.exists(os.path.join(RUNS, f"{name}-{k}")): k += 1
    r = Run(f"{name}-{k}", res); nodes = [1, 2, 3]
    vm_all(nodes, "rm -f /var/tmp/vsnap-* /var/tmp/vcmd-*")
    r.snap("before")
    T0 = time.time() + lead; cut_t = None; labels = []; jobs = []
    heal_at = heal_at or max(t for t, _ in steps) + 10
    for i, (t, act) in enumerate(steps):
        kind, *a = act; at = T0 + t
        if kind == "cut":
            cmds = {}
            for x, y in a[0]:
                cmds.setdefault(x, []).append(drop_rules(x, y)); cmds.setdefault(y, []).append(drop_rules(y, x))
            for c in (a[1] if len(a) > 1 else []): cmds.setdefault(c, []).append(CUTC)
            for n, c in cmds.items(): jobs.append((n, at, "; ".join(c)))
            cut_t = cut_t or at
        elif kind == "heal2":
            jobs += [(a[0], at, undrop_rules(a[0], a[1])), (a[1], at, undrop_rules(a[1], a[0]))]
        elif kind == "cutc": jobs.append((a[0], at, CUTC)); cut_t = cut_t or at
        elif kind == "healc": jobs.append((a[0], at, HEALC))
        elif kind == "snap":
            labels.append(a[0]); jobs += [(n, at, snapcmd(res, a[0])) for n in nodes]
        elif kind == "cmd": jobs.append((a[0], at, f"({a[1]}) > /var/tmp/vcmd-{i}.txt 2>&1"))
        elif kind == "killw": jobs.append((a[0], at, "pkill -f v-writer.py"))
        elif kind == "promote": r.promote_loop(a[0], at, at + a[1], a[2] if len(a) > 2 else "", sleep=wsleep)
        elif kind == "ctl": pass
    labels.append("before-heal"); jobs += [(n, T0 + heal_at - 0.5, snapcmd(res, "before-heal")) for n in nodes]
    jobs += [(n, T0 + heal_at, "iptables -F SPIKE") for n in nodes]
    par([lambda j=j: sched(j[0], j[1], j[2]) for j in jobs])
    r.log("SCHEDULED", len(jobs), "jobs; T0 %.3f, cut %s, heal %.3f" % (T0, cut_t and "%.3f" % cut_t, T0 + heal_at))
    r.writer(1, P_START, sleep=wsleep)
    for t, act in sorted((t, act) for t, act in steps if act[0] == "ctl"):   # controller steps run on the laptop
        time.sleep(max(0, T0 + t - time.time())); CTL("set", *act[1:]); r.log("CTL", act[1:])
    time.sleep(max(0, T0 + heal_at + 2 - time.time())); r.log("HEALED (scheduled)")
    for t, (_, n, c) in after_heal:
        time.sleep(t); o = vm(n, c); r.log("AFTER-HEAL CMD", n, c, "->", sanitize(o).strip().replace("\n", " | ")[:300])
    time.sleep(5); r.snap("heal-5s"); r.stop_writers(); synced = r.wait_synced(90); r.snap("after")
    for lab in labels:
        txt = "\n".join(vm(n, f"cat /var/tmp/vsnap-{lab}.txt 2>/dev/null") for n in nodes)
        open(os.path.join(r.dir, f"status-{lab}.txt"), "w").write(sanitize(txt))
    cmdout = "\n".join(f"== node {n}\n" + vm(n, "for f in /var/tmp/vcmd-*.txt; do [ -e $f ] && { echo \"-- $f\"; cat $f; }; done") for n in nodes)
    open(os.path.join(r.dir, "cmds.txt"), "w").write(sanitize(cmdout))
    r.fetch_local_logs(); r.collect()
    open(os.path.join(r.dir, "ctl.json"), "w").write(open(os.path.expanduser("~/.cache/nextgen-drbd-verify/vctl.json")).read())
    return r.verify(cut_t, synced)

CASES = {
 # (a) P cut from R, W and C; C promotes R (single attempt, 0.2 s window) 10 s later.
 "Wa": ("rw", [(0, ("cut", [(P, R), (P, W)], [P])), (6, ("snap", "partitioned")), (10, ("promote", R, 0.2))], {}),
 # (a) no witness: C marks R pending; R's promotion asks C through fence-peer. C demotes P 15 s after heal.
 "Na": ("rn", [(0, ("cut", [(P, R)], [P])), (6, ("snap", "partitioned")), (9, ("ctl", "pending", 2)), (10, ("promote", R, 0.2))],
        {"after_heal": [(8, ("cmd", P, "drbdadm status rn; drbdadm secondary rn; echo demote-while-open rc=$?")),
                        (1, ("cmd", P, "pkill -f v-writer.py; sleep 1; drbdadm secondary rn; echo demote-after-stopping-workload rc=$?"))]}),
 # (b) P+W | R+C; R tries to promote for 8 s.
 "Wb": ("rw", [(0, ("cut", [(P, R), (R, W)], [P])), (6, ("snap", "partitioned")), (10, ("promote", R, 8))], {}),
 # (c) R lost, P degraded with W; then P alone and R+W together; R tries for 5 s. Variants restart nodes first.
 "Wc": ("rw", [(0, ("cut", [(R, P), (R, W)])), (7, ("snap", "degraded")), (10, ("cut", [(P, W)])), (10.5, ("heal2", R, W)),
               (15, ("snap", "r-with-w")), (16, ("promote", R, 5))], {}),
 "Wc-rR": ("rw", [(0, ("cut", [(R, P), (R, W)])), (7, ("snap", "degraded")), (10, ("cut", [(P, W)])), (10.5, ("heal2", R, W)),
                  (13, ("cmd", R, "drbdadm down rw; drbdadm up rw; echo rc=$?")), (18, ("snap", "r-restarted")), (19, ("promote", R, 5))], {}),
 "Wc-rW": ("rw", [(0, ("cut", [(R, P), (R, W)])), (7, ("snap", "degraded")), (10, ("cut", [(P, W)])), (10.5, ("heal2", R, W)),
                  (13, ("cmd", W, "drbdadm down rw; drbdadm up rw; echo rc=$?")), (18, ("snap", "w-restarted")), (19, ("promote", R, 5))], {}),
 "Wc-rP": ("rw", [(0, ("cut", [(R, P), (R, W)])), (7, ("snap", "degraded")), (10, ("cut", [(P, W)])), (10.5, ("heal2", R, W)),
                  (12, ("killw", P)), (13, ("cmd", P, "drbdadm secondary rw; drbdadm down rw; drbdadm up rw; echo rc=$?")),
                  (18, ("snap", "p-restarted")), (19, ("promote", R, 5))], {}),
 "Wc-rAll": ("rw", [(0, ("cut", [(R, P), (R, W)])), (7, ("snap", "degraded")), (10, ("cut", [(P, W)])), (10.5, ("heal2", R, W)),
                  (12, ("killw", P)), (13, ("cmd", P, "drbdadm secondary rw; drbdadm down rw; drbdadm up rw; echo rc=$?")),
                  (13.5, ("cmd", R, "drbdadm down rw; drbdadm up rw; echo rc=$?")), (14, ("cmd", W, "drbdadm down rw; drbdadm up rw; echo rc=$?")),
                  (20, ("snap", "all-restarted")), (21, ("promote", R, 5))], {}),
 # (c) no witness: C allows degraded; P lost to C; R tries "drbdadm primary" directly (C refuses through fence-peer).
 "Nc": ("rn", [(-2, ("ctl", "allow_degraded", 1)), (0, ("cut", [(P, R)])), (7, ("snap", "degraded")), (10, ("cutc", P)),
               (13, ("promote", R, 3))], {}),
 "Nc-rR": ("rn", [(-2, ("ctl", "allow_degraded", 1)), (0, ("cut", [(P, R)])), (7, ("snap", "degraded")), (10, ("cutc", P)),
                  (11, ("cmd", R, "drbdadm down rn; drbdadm up rn; echo rc=$?")), (15, ("snap", "r-restarted")), (16, ("promote", R, 3))], {}),
 "Nc-rP": ("rn", [(-2, ("ctl", "allow_degraded", 1)), (0, ("cut", [(P, R)])), (7, ("snap", "degraded")), (10, ("cutc", P)),
                  (11, ("killw", P)), (12, ("cmd", P, "drbdadm secondary rn; drbdadm down rn; drbdadm up rn; echo rc=$?")),
                  (16, ("snap", "p-restarted")), (17, ("promote", R, 3))], {}),
 # (d) no witness; C unreachable from P, then P cut from R; held 20 s.
 "Nd": ("rn", [(-1, ("cutc", P)), (0, ("cut", [(P, R)])), (7, ("snap", "partitioned")), (20, ("snap", "held"))], {}),
}

from breaks import BREAKS
CASES.update(BREAKS)

if __name__ == "__main__":
    name = sys.argv[1]; reps = int(sys.argv[2]) if len(sys.argv) > 2 else 1
    res, steps, kw = CASES[name]
    other = "rn" if res == "rw" else "rw"
    vm_all([1, 2, 3], f"drbdadm down {other} 2>/dev/null; drbdsetup status {res} >/dev/null 2>&1 || drbdadm up {res} 2>/dev/null; true")
    for i in range(reps): run_steps(name, res, steps, **kw)
