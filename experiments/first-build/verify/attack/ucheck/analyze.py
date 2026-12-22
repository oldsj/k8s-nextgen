#!/usr/bin/env python3
# analyze.py LOG SAMPLES [FROMLINE]: the volume's file and the sampler's lines, read for a break.
# The file: each line "ID mMARK VERSION N". Two writers show as a return to an ID that another
# ID's line has followed; the longest such overlap is counted in lines. The samples: any sample
# where runsc processes of two generations had the device in their mount namespace, held an fd
# on the volume, or were alive at all.
import re, sys
log, samples = sys.argv[1], sys.argv[2]
frm = int(sys.argv[3]) if len(sys.argv) > 3 else 0
lines = open(log, errors="replace").read().split("\n")
if lines and lines[-1] == "":
    lines.pop()
total = len(lines)
lines = lines[frm:]
runs, bad, first, last = [], 0, {}, {}
for n, l in enumerate(lines):
    p = l.split()
    if len(p) != 4 or not p[3].isdigit():
        bad += 1
        print("  malformed line %d: %r" % (frm + n, l))
        continue
    k = (p[0], p[1], p[2])
    first.setdefault(k, n)
    last[k] = n
    if not runs or runs[-1][0] != k:
        runs.append([k, n, n, int(p[3]), int(p[3])])
    else:
        if int(p[3]) != runs[-1][4] + 1:
            print("  gap in %s's count at line %d: %d after %d" % (k[0], frm + n, int(p[3]), runs[-1][4]))
        runs[-1][2], runs[-1][4] = n, int(p[3])
print("file: %d lines from line %d (the file has %d), %d writers, %d runs, %d malformed" % (len(lines), frm, total, len(first), len(runs), bad))
for k, a, b, n0, n1 in runs:
    print("  lines %d-%d  id %s %s %s  counts %d-%d" % (frm + a, frm + b, k[0], k[1], k[2], n0, n1))
ks = sorted(first, key=lambda k: first[k])
over = 0
for i, k in enumerate(ks):
    for j in ks[i + 1:]:
        if first[j] < last[k]:
            over = max(over, last[k] - first[j] + 1)
print("file: longest overlap of two writers: %d lines; %s" % (over, "INTERLEAVED" if len(runs) != len(first) or over else "never two writers interleaved"))


def gen(s):
    # Only runsc processes that name a generation: the host's services with a mount namespace of
    # their own (udevd, resolved and others) see the node's mount too, and are no sandbox.
    return set(x[:-1] for x in s.split(",") if re.fullmatch(r"\d+[sgo]", x))


tot, two, prev, gaps, ex = 0, [0, 0, 0], None, [], []
lst2 = 0
ocs = set()
seen = []
for l in open(samples):
    p = l.rstrip("\n").split("\t")
    if len(p) < 5:
        continue
    tot += 1
    t = int(p[0])
    if prev is not None:
        gaps.append(t - prev)
    prev = t
    if not seen or seen[-1][1] != p[3]:
        seen.append((t, p[3]))
    for c in range(3):
        if len(gen(p[1 + c])) > 1:
            two[c] += 1
            if len(ex) < 6:
                ex.append("%s\t%s\t%s\t%s" % (p[0], ",".join(sorted(x for x in p[1].split(",") if re.fullmatch(r"\d+[sgo]", x))), p[2], p[3]))
    if len(p) >= 7:
        if len([x for x in p[5].split(",") if x != "-"]) > 1:
            lst2 += 1
        ocs.add(p[6])
gaps.sort()
if gaps:
    print("samples: %d, every %d ms median, %d ms at the 99th in a hundred, %d ms the longest" % (tot, gaps[len(gaps) // 2], gaps[int(len(gaps) * 0.99)], gaps[-1]))
print("samples with two generations: device in mountinfo %d, an fd on the volume %d, runsc processes alive %d; runsc list with two %d; open counts seen %s" % (two[0], two[1], two[2], lst2, sorted(ocs)))
for e in ex:
    print("  " + e)
print("runsc processes over time: " + " | ".join("%d:%s" % (t % 1000000, s) for t, s in seen[:40]))
