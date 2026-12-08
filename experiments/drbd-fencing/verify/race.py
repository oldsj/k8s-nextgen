#!/usr/bin/env python3
"""race.py MODE N : randomised race loops on the W config (witness, quorum majority, no fence handler).
MODE A  "ack after the cut, and promotion racing P's last ack": P (about 870 acked 4 KiB O_DIRECT|O_DSYNC writes/s)
        is cut from R at a random instant, and from W after a random stagger of -2 to +5 s (negative: W first).
        R tries `drbdadm primary` every 50 ms from a random 0-6 s after the first cut until 14 s after it.
MODE B  "both sides see the witness": only the P-R link is cut; W still reaches both. P's writer pauses around the cut
        in half the runs (so P may notice the loss later than R). R tries to promote every 50 ms from a random
        0-6 s after the cut. Heal 16 s after the cut.
Each iteration ends with heal, resync and the acknowledged-write check. Every step is scheduled inside the VMs."""
import json, os, random, sys, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__))); from vlib import *
mode, N = sys.argv[1], int(sys.argv[2])
summ = open(os.path.join(RUNS, f"race-{mode}.txt"), "a")
vm_all([1, 2, 3], "drbdadm down rn 2>/dev/null; drbdsetup status rw >/dev/null 2>&1 || drbdadm up rw; true")
for it in range(N):
    ok, s = reset("rw")
    if not ok:
        time.sleep(5); ok, s = reset("rw")
        if not ok: print("RESET FAILED", sanitize(s)[:500]); summ.write("RESET FAILED\n"); break
    k = 1
    while os.path.exists(os.path.join(RUNS, f"race{mode}-{k}")): k += 1
    r = Run(f"race{mode}-{k}", "rw")
    T0 = time.time() + 4; tc = T0 + random.uniform(0, 1); jobs = []; pause = None
    if mode == "A":
        st = random.uniform(-2, 5); tw = tc + st
        jobs += [(1, tc, drop_rules(1, 2)), (2, tc, drop_rules(2, 1)), (1, tw, drop_rules(1, 3)), (3, tw, drop_rules(3, 1))]
        t1 = min(tc, tw); pd = random.uniform(0, 6); info = {"stagger_w": round(st, 3), "promote_from": round(pd, 3)}
    else:
        jobs += [(1, tc, drop_rules(1, 2)), (2, tc, drop_rules(2, 1))]; t1 = tc; pd = random.uniform(0, 6)
        if random.random() < 0.5: pause = (tc - random.uniform(0, 1), tc + random.uniform(0, 6))
        info = {"promote_from": round(pd, 3), "p_pause": pause and [round(pause[0] - tc, 2), round(pause[1] - tc, 2)]}
    jobs += [(n, t1 + 16, "iptables -F SPIKE") for n in (1, 2, 3)]
    par([lambda j=j: sched(*j) for j in jobs])
    r.promote_loop(2, t1 + pd, t1 + 14, sleep=0.004)
    r.writer(1, P_START, sleep=0.004, pause=pause)
    time.sleep(max(0, t1 + 18 - time.time()))
    time.sleep(3); r.stop_writers(); synced = r.wait_synced(60)
    r.fetch_local_logs(); r.collect(); v = r.verify(t1)
    a = r.acks(); pa = a.get(1, {"acks": {}})["acks"]
    lastp = max([t for _, t in pa.values()], default=0) - t1
    late = sum(1 for _, t in pa.values() if t > t1 + 0.2)
    line = dict(run=r.id, **info, promoted=v["promoted_at"] is not None,
                promoted_after_cut=v["promoted_at"] and round(v["promoted_at"] - t1, 3), p_acks_after_cut=v["acks_after_cut"].get(1, 0),
                p_acks_after_cut_plus_200ms=late, p_last_ack_vs_cut=round(lastp, 3), r_acks=v["acks"].get(2, 0),
                lost=v["lost"], p_acks_after_promotion=v["p_acks_after_promotion"], split_brain=v["split_brain_lines"],
                identical=v.get("identical"), synced=synced, unsafe=v["unsafe"] or not synced)
    summ.write(json.dumps(line) + "\n"); summ.flush(); print("ITER", it, json.dumps(line), flush=True)
