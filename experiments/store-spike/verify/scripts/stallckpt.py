#!/usr/bin/env python3
"""For a trace with explicit checkpoints (ckpt=app or smart): how many stall episodes (decisions over THR ms,
overlapping [t0, done] merged) contain a checkpoint run by the apply goroutine, and how many checkpoints start a stall."""
import csv, sys
path = sys.argv[1]; thr = float(sys.argv[2]) if len(sys.argv) > 2 else 50
rows = []
for x in csv.DictReader(open(path)):
    try: rows.append({k: int(v) for k, v in x.items()})
    except ValueError: pass
t_start = min(r['t0'] for r in rows); rows = [r for r in rows if r['t0'] - t_start > 5e9]
ck = sorted({(r['committed'], r['ckpt_done']) for r in rows if r['ckpt_ran']})
slow = sorted((r['t0'], r['done']) for r in rows if (r['done'] - r['t0']) / 1e6 > thr)
ep = []
for a, b in slow:
    if ep and a <= ep[-1][1]: ep[-1][1] = max(ep[-1][1], b)
    else: ep.append([a, b])
with_ck = sum(1 for a, b in ep if any(a <= c0 <= b for c0, c1 in ck))
ck_in = sum(1 for c0, c1 in ck if any(a <= c0 <= b for a, b in ep))
long_ck = [c for c in ck if (c[1] - c[0]) / 1e6 > 20]
print(f"{path}: {len(ep)} stall episodes, {with_ck} ({100*with_ck/max(1,len(ep)):.0f}%) contain an apply-path checkpoint; "
      f"{len(ck)} checkpoints, {ck_in} inside a stall; checkpoints over 20 ms: {len(long_ck)}")
