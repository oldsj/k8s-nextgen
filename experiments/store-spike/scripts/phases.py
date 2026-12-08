"""Per-phase window stats from a member CSV: offered, applied in window, CPU cores, peak WAL."""
import csv, sys
from collections import OrderedDict
for f in sys.argv[1:]:
    rows = list(csv.DictReader(open(f)))
    agg = OrderedDict()
    for r in rows:
        p = r['phase']
        if not p: continue
        a = agg.setdefault(p, dict(off=0, app=0, n=0, cpu=[], wal=0, lead=r['role']))
        a['off'] += int(r['offered']); a['app'] += int(r['applied']); a['n'] += 1
        a['cpu'].append(float(r['cpu_s'])); a['wal'] = max(a['wal'], int(r['wal_bytes']))
    print(f)
    for p, a in agg.items():
        cpu = (a['cpu'][-1] - a['cpu'][0]) / max(1, a['n'] - 1)
        pct = 100 * a['app'] / a['off'] if a['off'] else 0
        print(f"  {p:>7} secs={a['n']} offered={a['off']} applied_in_window={a['app']} ({pct:.1f}%) cpu={cpu:.2f} wal_peak_MB={a['wal']/1e6:.0f}")
    lc = rows[-1]['leader_changes'] if rows else '?'
    print(f"  leader_changes={lc} max_term={max(int(r['term']) for r in rows)}")
