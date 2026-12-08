#!/usr/bin/env python3
"""dual.py N [quorum-only]: the live-move dual-primary window, repeated with a partition at a random point.
Config: W resource with `fencing resource-and-stonith` and the controller's fence-peer handler (the note's D-c), unless
"quorum-only". The controller is told R is the move's destination (pending=2). Each run: P writes; at +1 s
allow-two-primaries is switched on at run time on all three; at +2 s R is promoted and writes too; the window lasts a
random 2-6 s, after which P stops writing and demotes (the end of a migration). The P-R link (only) is cut at a random
instant from 0.5 s before R's promotion to 1 s after P's demotion. Heal 15 s after the cut."""
import json, os, random, subprocess, sys, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__))); from vlib import *
N = int(sys.argv[1]); qonly = len(sys.argv) > 2
CTL = lambda *a: subprocess.run(["python3", os.path.join(HERE, "vctl.py")] + [str(x) for x in a])
subprocess.run(["python3", os.path.join(HERE, "vconf.py")] + ([] if qonly else ["--rw-fence"]))
summ = open(os.path.join(RUNS, "dual%s.txt" % ("-qonly" if qonly else "")), "a")
for it in range(N):
    ok, s = reset("rw")
    if not ok:
        time.sleep(5); ok, s = reset("rw")
        if not ok: print("RESET FAILED", sanitize(s)[:500]); break
    CTL("set", "pending", 2)
    k = 1
    while os.path.exists(os.path.join(RUNS, f"dual{'Q' if qonly else ''}-{k}")): k += 1
    r = Run(f"dual{'Q' if qonly else ''}-{k}", "rw")
    T0 = time.time() + 4; wl = random.uniform(2, 6); tp = T0 + 2; td = tp + wl
    tc = random.uniform(tp - 0.5, td + 1)
    jobs = [(n, T0 + 1, "drbdadm net-options --allow-two-primaries=yes rw") for n in (1, 2, 3)]
    jobs += [(1, td, "pkill -f v-writer.py; sleep 0.3; drbdadm secondary rw > /var/tmp/vcmd-demote.txt 2>&1; echo rc=$? >> /var/tmp/vcmd-demote.txt")]
    jobs += [(1, tc, drop_rules(1, 2)), (2, tc, drop_rules(2, 1))]
    jobs += [(n, tc + 15, "iptables -F SPIKE") for n in (1, 2, 3)]
    vm(1, "rm -f /var/tmp/vcmd-demote.txt")
    par([lambda j=j: sched(*j) for j in jobs])
    r.promote_loop(2, tp, tp + 1, sleep=0.004)
    r.writer(1, P_START, sleep=0.004)
    time.sleep(max(0, tc + 17 - time.time()))
    st = status_text([1, 2, 3], "rw")
    open(os.path.join(r.dir, "status-heal-2s.txt"), "w").write(sanitize(st))
    # after the heal: a node left Primary with force-io-failures or StandAlone is reported, then cleared by reset
    time.sleep(8); r.stop_writers(); synced = r.wait_synced(40)
    r.fetch_local_logs(); r.collect()
    dem = vm(1, "cat /var/tmp/vcmd-demote.txt 2>/dev/null").strip().replace("\n", " ")
    v = r.verify(tc); a = r.acks()
    after = {n: sum(1 for _, t in a[n]["acks"].values() if t > tc + 0.2) for n in a}
    line = dict(run=r.id, window_s=round(wl, 2), cut_vs_promote=round(tc - tp, 2), cut_vs_demote=round(tc - td, 2),
                promoted=a.get(2, {}).get("promoted") is not None, demote=dem[:80],
                acks_after_cut_plus_200ms=after, both_wrote_after_cut=all(after.get(n, 0) > 0 for n in (1, 2)),
                lost=v["lost"], split_brain=v["split_brain_lines"], identical=v.get("identical"), synced=synced,
                unsafe=bool(sum(v["lost"].values()) or v["split_brain_lines"] or not v.get("identical", True) or all(after.get(n, 0) > 0 for n in (1, 2)) or not synced))
    summ.write(json.dumps(line) + "\n"); summ.flush(); print("ITER", it, json.dumps(line), flush=True)
