#!/usr/bin/env python3
"""cases.py NAME [REPEATS]: reruns the note's key cases (and the break cases) as timed step lists.
Each run: reset to "VM 1 sole primary, all UpToDate", writer on P, steps, heal, resync, verify (every acknowledged
block read back with O_DIRECT from both backing disks, SHA-256 of both data areas, split-brain lines in the kernel log)."""
import os, subprocess, sys, threading, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__))); from vlib import *
CTL = lambda *a: subprocess.run(["python3", os.path.join(HERE, "vctl.py")] + [str(x) for x in a])

def run_steps(name, res, steps, wsleep=0.02, ctl_setup=(), heal_at=None, after_heal=(), ctl_current="1,2"):
    ok, s = reset(res, ctl_current=ctl_current)
    if not ok: print("RESET FAILED", sanitize(s)); return None
    for k, v in ctl_setup: CTL("set", k, v)
    k = 1
    while os.path.exists(os.path.join(RUNS, f"{name}-{k}")): k += 1
    r = Run(f"{name}-{k}", res)
    stop_probe = threading.Event()
    def probe():
        bad = set()
        while not stop_probe.is_set():
            for n in (1, 2, 3):
                o = vm(n, "echo alive", timeout=6)
                if "alive" not in o and n not in bad: bad.add(n); r.log("SSH-PROBE node", n, "NOT ANSWERING")
                elif "alive" in o and n in bad: bad.discard(n); r.log("SSH-PROBE node", n, "back")
            stop_probe.wait(2)
    threading.Thread(target=probe, daemon=True).start()
    r.snap("before"); T0 = time.time(); r.writer(1, P_START, sleep=wsleep); cut_t = None
    for t, act in steps:
        time.sleep(max(0, T0 + t - time.time()))
        kind, *a = act
        if kind == "cut":          # cut pairs simultaneously (scheduled in the VMs 0.5 s ahead)
            tc = time.time() + 0.5; cmds = {}
            for x, y in a[0]:
                cmds.setdefault(x, []).append(drop_rules(x, y)); cmds.setdefault(y, []).append(drop_rules(y, x))
            for c in a[1] if len(a) > 1 else []: cmds.setdefault(c, []).append(CUTC)
            par([lambda n=n: sched(n, tc, "; ".join(c)) for n, c in cmds.items()])
            par([lambda n=n: sched(n, tc + 150, "iptables -F SPIKE") for n in (1, 2, 3)])  # watchdog
            time.sleep(max(0, tc - time.time()) + 0.05); cut_t = cut_t or tc; r.log("CUT", a, "at %.3f" % tc)
        elif kind == "heal2": heal2(*a); r.log("HEAL2", a)
        elif kind == "cutc": vm(a[0], CUTC); r.log("CUTC", a[0])
        elif kind == "healc": vm(a[0], HEALC); r.log("HEALC", a[0])
        elif kind == "snap": r.snap(a[0])
        elif kind == "promote":    # promote loop on node a[0] for a[1] seconds, then a writer there if it worked
            r.promote_loop(a[0], time.time(), time.time() + a[1], a[2] if len(a) > 2 else "", sleep=wsleep)
            time.sleep(a[1] + 0.3)
        elif kind == "cmd": o = vm(a[0], a[1]); r.log("CMD", a[0], a[1], "->", sanitize(o).strip().replace("\n", " | ")[:400])
        elif kind == "ctl": CTL("set", *a); r.log("CTL", a)
        elif kind == "killw": vm(a[0], "pkill -f v-writer.py; true"); r.log("KILLW", a[0])
        elif kind == "sleep": time.sleep(a[0])
    r.snap("before-heal"); heal_all(); r.log("HEAL ALL")
    for t, act in after_heal:
        time.sleep(t); o = vm(act[1], act[2]); r.log("AFTER-HEAL CMD", act[1], act[2], "->", sanitize(o).strip().replace("\n", " | ")[:300])
    time.sleep(5); r.snap("heal-5s"); r.stop_writers(); r.wait_synced(90); r.snap("after"); r.collect()
    open(os.path.join(r.dir, "ctl.json"), "w").write(open(os.path.expanduser("~/.cache/nextgen-drbd-verify/vctl.json")).read())
    v = r.verify(cut_t); stop_probe.set(); return v

P, R, W = 1, 2, 3
CASES = {
 # (a) P cut from R, W and C; C promotes R (single attempt) 10 s later.
 "Wa": ("rw", [(3, ("cut", [(P, R), (P, W)], [P])), (8, ("snap", "partitioned")), (13, ("promote", R, 0.2))], {}),
 # (a) no witness: C marks R pending; R's promotion asks C through fence-peer.
 "Na": ("rn", [(3, ("cut", [(P, R)], [P])), (8, ("snap", "partitioned")), (12, ("ctl", "pending", 2)), (13, ("promote", R, 0.2))],
        {"after_heal": [(15, ("cmd", P, "drbdadm secondary rn; echo rc=$?"))]}),
 # (b) P+W | R+C; R tries to promote for 8 s.
 "Wb": ("rw", [(3, ("cut", [(P, R), (R, W)], [P])), (8, ("snap", "partitioned")), (13, ("promote", R, 8))], {}),
 # (c) R lost, P degraded with W; then P alone and R+W together; R tries for 5 s. Variants restart nodes first.
 "Wc": ("rw", [(3, ("cut", [(R, P), (R, W)])), (10, ("snap", "degraded")), (13, ("cut", [(P, W)])), (13.8, ("heal2", R, W)),
               (18, ("snap", "r-with-w")), (19, ("promote", R, 5))], {}),
 "Wc-rR": ("rw", [(3, ("cut", [(R, P), (R, W)])), (10, ("snap", "degraded")), (13, ("cut", [(P, W)])), (13.8, ("heal2", R, W)),
                  (16, ("cmd", R, "drbdadm down rw; drbdadm up rw; echo rc=$?")), (21, ("snap", "r-restarted")), (22, ("promote", R, 5))], {}),
 "Wc-rW": ("rw", [(3, ("cut", [(R, P), (R, W)])), (10, ("snap", "degraded")), (13, ("cut", [(P, W)])), (13.8, ("heal2", R, W)),
                  (16, ("cmd", W, "drbdadm down rw; drbdadm up rw; echo rc=$?")), (21, ("snap", "w-restarted")), (22, ("promote", R, 5))], {}),
 "Wc-rP": ("rw", [(3, ("cut", [(R, P), (R, W)])), (10, ("snap", "degraded")), (13, ("cut", [(P, W)])), (13.8, ("heal2", R, W)),
                  (15, ("killw", P)), (16, ("cmd", P, "drbdadm secondary rw; drbdadm down rw; drbdadm up rw; echo rc=$?")),
                  (21, ("snap", "p-restarted")), (22, ("promote", R, 5))], {}),
 "Wc-rAll": ("rw", [(3, ("cut", [(R, P), (R, W)])), (10, ("snap", "degraded")), (13, ("cut", [(P, W)])), (13.8, ("heal2", R, W)),
                  (15, ("killw", P)), (16, ("cmd", P, "drbdadm secondary rw; drbdadm down rw; drbdadm up rw; echo rc=$?")),
                  (17, ("cmd", R, "drbdadm down rw; drbdadm up rw; echo rc=$?")), (18, ("cmd", W, "drbdadm down rw; drbdadm up rw; echo rc=$?")),
                  (23, ("snap", "all-restarted")), (24, ("promote", R, 5))], {}),
 # (c) no witness: C allows degraded; P lost to C; C refuses R; drbdadm primary on R directly; restart variants.
 "Nc": ("rn", [(1, ("ctl", "allow_degraded", 1)), (3, ("cut", [(P, R)])), (10, ("snap", "degraded")), (13, ("cutc", P)),
               (16, ("promote", R, 3))], {}),
 "Nc-rR": ("rn", [(1, ("ctl", "allow_degraded", 1)), (3, ("cut", [(P, R)])), (10, ("snap", "degraded")), (13, ("cutc", P)),
                  (14, ("cmd", R, "drbdadm down rn; drbdadm up rn; echo rc=$?")), (18, ("snap", "r-restarted")), (19, ("promote", R, 3))], {}),
 "Nc-rP": ("rn", [(1, ("ctl", "allow_degraded", 1)), (3, ("cut", [(P, R)])), (10, ("snap", "degraded")), (13, ("cutc", P)),
                  (14, ("killw", P)), (15, ("cmd", P, "drbdadm secondary rn; drbdadm down rn; drbdadm up rn; echo rc=$?")),
                  (19, ("snap", "p-restarted")), (20, ("promote", R, 3))], {}),
 # (d) no witness; C unreachable from P, then P cut from R; held 20 s.
 "Nd": ("rn", [(2, ("cutc", P)), (3, ("cut", [(P, R)])), (10, ("snap", "partitioned")), (23, ("snap", "held"))], {}),
}

if __name__ == "__main__":
    name = sys.argv[1]; reps = int(sys.argv[2]) if len(sys.argv) > 2 else 1
    res, steps, kw = CASES[name]
    other = "rn" if res == "rw" else "rw"
    vm_all([1, 2, 3], f"drbdadm down {other} 2>/dev/null; drbdsetup status {res} >/dev/null 2>&1 || drbdadm up {res} 2>/dev/null; true")
    for i in range(reps): run_steps(name, res, steps, **kw)
