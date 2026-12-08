#!/usr/bin/env python3
"""p99why.py CSV: per-second correlation of the leader's p99 with each diagnostic column, and distributions."""
import csv, math, statistics as st, sys
rows = [r for r in csv.DictReader(open(sys.argv[1])) if r['phase'] not in ('', None)]
col = lambda c: [float(r[c]) for r in rows]
def corr(a, b):
    ma, mb = st.mean(a), st.mean(b)
    d = math.sqrt(sum((x-ma)**2 for x in a) * sum((y-mb)**2 for y in b))
    return sum((x-ma)*(y-mb) for x, y in zip(a, b)) / d if d else float('nan')
p99 = col('p99_ms'); print(f"secs={len(rows)} p99 per-second median={sorted(p99)[len(p99)//2]:.0f} max={max(p99):.0f}")
for c in ['fsync_ms_p99','apply_tx_ms_max','commit_ms_max','commit_ms_sum','bg_ckpt_ms','batch_avg','dev_w_ios','dev_w_kb','dev_busy_ms','wal_bytes']:
    if c not in rows[0]: continue
    v = sorted(col(c)); print(f"{c:16s} corr={corr(p99, col(c)):+.2f} median={v[len(v)//2]:.1f} p90={v[int(len(v)*.9)]:.1f} max={v[-1]:.1f}")
