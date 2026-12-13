import json, re, sys
# analyse.py HISTORY-OF-WORKLOAD DECISIONS-OF-VOLUME REPO.json: every order of the volume held
# against the workload's hold at that index; withdrawals; backups at the target the record lacks.
revs = []
cur = None
for line in open(sys.argv[1]):
    m = re.match(r"^rev (\S+) at index (\d+)\.(\d+) by (\S+), (\S+)", line)
    if m:
        cur = {"idx": (int(m.group(2)), int(m.group(3))), "state": m.group(5).strip(), "hold": None}
        revs.append(cur)
    m = re.match(r'^\s+hold = "(\w+)"', line)
    if m and cur:
        cur["hold"] = m.group(1)
print("w1 revisions:", len(revs), "last:", revs[-1])
decs = []
for line in open(sys.argv[2]):
    m = re.match(r"^(\d+)\.(\d+) (\S+) (.*)$", line)
    if m:
        decs.append(((int(m.group(1)), int(m.group(2))), m.group(3), m.group(4)))
def at(i):
    r = None
    for x in revs:
        if x["idx"] <= i:
            r = x
    return r
orders = [d for d in decs if " orders run " in d[2]]
bad = [(d, at(d[0])) for d in orders if at(d[0]) and at(d[0])["hold"] == "recovering"]
print("orders of v1:", len(orders), "; decided at an index where w1's newest revision read hold recovering:", len(bad))
for d, r in bad:
    print("   order at %d.%d; w1 rev at %d.%d hold %s state %s: %s" % (d[0] + r["idx"] + (r["hold"], r["state"], d[2][:150])))
wd = [d for d in decs if " is withdrawn" in d[2]]
print("withdrawals:", len(wd))
for d in wd:
    r = at(d[0])
    o = [x for x in orders if x[0] < d[0]][-1]
    print("   withdrawn at %d.%d (%s); the hold was set at %d.%d; the run's order was at %d.%d" % (d[0] + (d[2][17:60],) + r["idx"] + o[0]))
bs = json.load(open(sys.argv[3]))
txt = open(sys.argv[2]).read()
miss = [b for b in bs if b["id"] not in txt]
print("backups of v1 at the target:", len(bs), "; not in any decision about the volume:", len(miss))
for b in miss:
    print("   ", b["id"][:16], b["taken_at"])
lifts = [revs[i] for i in range(1, len(revs)) if revs[i]["hold"] == "none" and revs[i - 1]["hold"] == "recovering"]
gaps = []
for l in lifts:
    nxt = [o for o in orders if o[0] > l["idx"]]
    gaps.append(nxt[0][0][1] - l["idx"][1] if nxt else None)
print("lifts:", len(lifts), "; indexes from each lift to the next order of v1:", sorted(set(g for g in gaps if g is not None)), "; lifts with no later order:", gaps.count(None))
holds = [revs[i] for i in range(1, len(revs)) if revs[i]["hold"] == "recovering" and revs[i - 1]["hold"] != "recovering"]
print("holds set:", len(holds))
