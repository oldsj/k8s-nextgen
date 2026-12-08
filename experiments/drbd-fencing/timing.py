#!/usr/bin/env python3
"""timing.py: from runs/{W-a,N-a}-*: C decides -> primary returned -> first write acked (clock of R's VM),
and cut -> P frozen (P's own clock: last cut rule applied on P to the kernel's susp-io line)."""
import glob, os, re, statistics as S
D = os.path.join(os.path.dirname(os.path.abspath(__file__)), "runs")
rows = {}
for sc in ("W-a", "N-a"):
    for r in sorted([r for r in glob.glob(f"{D}/{sc}-[0-9]*") if "invalid" not in r]):
        try:
            t = open(f"{r}/replace-2.txt").read()
            dec = float(re.search(r"DECIDE (\S+)", t).group(1)); pri = float(re.search(r"PRIMARY_RC 0 (\S+)", t).group(1))
            ack = float(re.search(r"WRITE_ACK (\S+)", t).group(1))
            cuts = [float(l.split()[0]) for l in open(f"{r}/handler-net-1.log") if re.search(r" cut 1-", l)]
            frz = [float(l.split()[0]) for l in open(f"{r}/kern-1.log") if "susp-io( no ->" in l]
            rows.setdefault(sc, []).append(((pri - dec) * 1000, (ack - pri) * 1000, (ack - dec) * 1000, frz[0] - max(cuts) if frz else None))
        except Exception as e:
            print("skip", r, e)
names = ["decide -> primary (ms)", "primary -> first write acked (ms)", "decide -> first write acked (ms)", "cut -> P frozen (s)"]
print("| Measure | Config | n | min | median | max |\n|---|---|---|---|---|---|")
for sc, rs in rows.items():
    for i, nm in enumerate(names):
        v = [x[i] for x in rs if x[i] is not None]
        if v:
            print(f"| {nm} | {sc[0]} | {len(v)} | {min(v):.1f} | {S.median(v):.1f} | {max(v):.1f} |")
