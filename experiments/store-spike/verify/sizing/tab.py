#!/usr/bin/env python3
"""One markdown row per run: tab.py RUN [RUN...] (names of results/RUN-m1-summary.json)."""
import json, os, re, sys
H = os.path.dirname(os.path.abspath(__file__))
print('| Run | Applied/s | p50 ms | p99 ms, whole run | p99 ms after 5 s | max ms | Checkpoints: n, p50 / p99 / max ms | Log peak MB | Disk bytes per decision | Load start / end |')
print('|---|---|---|---|---|---|---|---|---|---|')
for run in sys.argv[1:]:
    p = os.path.join(H, 'results', run + '-m1-summary.json')
    if not os.path.exists(p):
        print('| `%s` | no summary |' % run); continue
    s = json.load(open(p)); z = s.get('sizing', {})
    ph = s['phases'][0]
    rate = ph['applied'] / (ph['apply_span_s'] or 1)
    ck = []
    peak = 0
    for n, t in z.get('targets', {}).items():
        peak += t['wal_peak_file_bytes'] or t['wal_peak_bytes']
        parts = []
        if t['bg_n']: parts.append('bg %d, %.0f / %.0f / %.0f' % (t['bg_n'], t['bg_p50_ms'], t['bg_p99_ms'], t['bg_max_ms']))
        if t.get('rst_n'): parts.append('restart %d, %.0f / %.0f' % (t['rst_n'], t['rst_p50_ms'], t['rst_max_ms']))
        if t['app_n']: parts.append('apply loop %d, %.0f / %.0f / %.0f' % (t['app_n'], t['app_p50_ms'], t['app_p99_ms'], t['app_max_ms']))
        if not parts: parts.append('in COMMIT: %d log restarts' % t['wal_restarts'])
        ck.append(('%s: ' % n if len(z['targets']) > 1 else '') + '; '.join(parts))
    txt = open(os.path.join(H, 'results', run + '.txt')).read()
    la = re.findall(r'load averages?: ([\d.]+)', txt)
    if peak == 0:
        m = re.search(r'max WAL sampled: (\d+) MB', txt); peak = int(m.group(1)) * 2**20 if m else 0
    m5 = re.search(r'applied latency\s+p50\s+[\d.]+\s+p99\s+([\d.]+)', txt)
    print('| `%s` | %.0f | %.1f | %.1f | **%s** | %.0f | %s | %.0f | %.0f | %s |' % (run, rate, ph['p50_ms'], ph['p99_ms'], m5.group(1) if m5 else '?', ph['max_ms'], ' / '.join(ck) if ck else '',
          peak / 2**20, z.get('disk_bytes_per_decision', 0), ' / '.join(la[:2])))
