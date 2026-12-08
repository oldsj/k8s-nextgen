#!/usr/bin/env python3
"""Print one run's headline figures from its summary JSON. usage: summ.py RUN-m1-summary.json [--row]"""
import json, os, sys
p = sys.argv[1]
if not os.path.exists(p):
    print("no summary"); sys.exit()
s = json.load(open(p))
z = s.get('sizing', {})
for ph in s.get('phases', []):
    sp = ph['apply_span_s'] or 1
    print('phase %-6s offered %d applied %d (%.1f/s over %.0f s) p50 %.1f p99 %.1f p99.9 %.1f max %.1f ms' % (
        ph['phase'], ph['offered'], ph['applied'], ph['applied'] / sp, sp, ph['p50_ms'], ph['p99_ms'], ph['p999_ms'], ph['max_ms']))
print('raft log sync per Ready:', s.get('raftlog_fsync'))
print('why=%s decisions=%s cores=%.2f peak_resident=%.0f MB footprint=%.0f MB' % (z.get('why'), z.get('decisions'), z.get('cores', 0),
      z.get('peak_resident_bytes', 0) / 2**20, z.get('peak_footprint_bytes', 0) / 2**20))
print('bytes/decision: disk %.0f  WAL %.0f  raft %.0f  bg-ckpt pages %.0f  stored %.0f' % tuple(
    z.get(k, 0) or 0 for k in ['disk_bytes_per_decision', 'wal_bytes_per_decision', 'raft_bytes_per_decision', 'bg_ckpt_page_bytes_per_decision', 'stored_bytes_per_decision']))
print('db start %.0f MB end %s MB final ckpt %s ms' % (z.get('db_start_bytes', 0) / 2**20, round(z['db_end_bytes'] / 2**20) if 'db_end_bytes' in z else '?', z.get('final_ckpt_ms')))
for n, t in z.get('targets', {}).items():
    print('[%s] WAL peak %.1f MB (file %.1f MB) restarts %d | bg ckpt n %d p50 %.1f p99 %.1f max %.1f ms, frames %d distinct %d (p50 %.0f/ckpt) | restart ckpt n %d p50 %.1f max %.1f | backstop ckpt n %d p50 %.1f p99 %.1f max %.1f ms' % (
        n, t['wal_peak_bytes'] / 2**20, t['wal_peak_file_bytes'] / 2**20, t['wal_restarts'], t['bg_n'], t['bg_p50_ms'], t['bg_p99_ms'], t['bg_max_ms'],
        t['bg_frames'], t['bg_distinct_pages'], t['bg_distinct_p50'], t.get('rst_n', 0), t.get('rst_p50_ms', 0), t.get('rst_max_ms', 0), t['app_n'], t['app_p50_ms'], t['app_p99_ms'], t['app_max_ms']))
    if t.get('pages_by_btree'):
        tot = sum(t['pages_by_btree'].values()) or 1
        top = sorted(t['pages_by_btree'].items(), key=lambda x: -x[1])[:8]
        print('   pages by b-tree: ' + ', '.join('%s %.0f%%' % (k, 100 * v / tot) for k, v in top))
