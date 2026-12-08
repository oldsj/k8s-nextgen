#!/usr/bin/env python3
"""Medians and ranges of the rerun cases in results/r<round>-<layout>.txt."""
import glob, re, statistics, sys, os
d = os.path.join(os.path.dirname(os.path.abspath(__file__)), "results")
metrics = {}
def put(layout, key, v):
    metrics.setdefault(key, {}).setdefault(layout, []).append(v)
for f in sorted(glob.glob(d + "/r[0-9]*-*.txt")):
    L = re.search(r"r\d+-(\w+)\.txt", f).group(1)
    for line in open(f):
        m = re.match(r"write layout=\w+ batch=(\d+) .*rows/s=(\d+) batch_p50_ms=([\d.]+) batch_p99_ms=([\d.]+)", line)
        if m:
            put(L, f"write {m[1]}/tx rows/s", float(m[2])); put(L, f"write {m[1]}/tx p99 ms", float(m[4]))
        m = re.match(r"read layout=\w+ q=(\w+) runs=\d+ p50_ms=([\d.]+) p99_ms=([\d.]+)", line)
        if m:
            put(L, f"{m[1]} p50 ms", float(m[2])); put(L, f"{m[1]} p99 ms", float(m[3]))
        m = re.match(r"ddl layout=\w+ op=new_kind_with_100_objects tx_ms=([\d.]+)", line)
        if m:
            put(L, "new kind + 100 objects ms", float(m[1]))
        m = re.match(r"ddl layout=\w+ op=add_optional_field tx_ms=([\d.]+)", line)
        if m:
            put(L, "add optional field ms", float(m[1]))
        m = re.match(r"ddl layout=\w+ op=index_existing_field\S+ tx_ms=([\d.]+)", line)
        if m:
            put(L, "index existing field ms", float(m[1]))
        m = re.match(r"mig layout=\w+ variant=rows objects=\d+ leader_eval_ms=([\d.]+) apply_tx_ms=([\d.]+) \(commit ([\d.]+)\)", line)
        if m:
            put(L, "migration apply s", float(m[2]) / 1000); put(L, "migration commit s", float(m[3]) / 1000)
for k, v in metrics.items():
    cells = []
    for L in ("A", "B", "BJ"):
        xs = v.get(L, [])
        if not xs:
            cells.append("-"); continue
        med = statistics.median(xs)
        cells.append(f"{med:.3g} ({min(xs):.3g}-{max(xs):.3g}, n={len(xs)})")
    print(f"| {k} | " + " | ".join(cells) + " |")
