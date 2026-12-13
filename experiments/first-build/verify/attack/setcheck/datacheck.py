# datacheck.py A B STATED LIVEA LIVEB: A and B are the counter files to judge (fetched from a
# backup, or as they are after a restore); LIVEA and LIVEB are the files as the writer left them.
# Every live row stamped at or before STATED must be in A and in B, and the last counters of A
# and B must be equal, or A's one ahead (the writer writes A first).
import sys, datetime
a, b, st, la, lb = sys.argv[1:6]
def rows(p):
    out = []
    for l in open(p, "rb").read().splitlines():
        f = l.split()
        if len(f) == 2:
            out.append((int(f[0]), float(f[1])))
    return out
s = st.rstrip("Z")
frac = "0"
if "." in s:
    s, frac = s.split(".")
ts = datetime.datetime.strptime(s, "%Y-%m-%dT%H:%M:%S").replace(tzinfo=datetime.timezone.utc).timestamp() + float("0." + frac)
ok = True
res = []
for name, p, lp in (("tasks-db", a, la), ("tasks-files", b, lb)):
    r, lr = rows(p), rows(lp)
    due = [x for x in lr if x[1] <= ts]
    have = set(x[0] for x in r)
    missing = [x[0] for x in due if x[0] not in have]
    after = [x for x in r if x[1] > ts]
    last = r[-1] if r else (0, 0.0)
    res.append(last[0])
    print("  %s: rows %d, last counter %d written %.3f s %s the stated time; live rows at or before the stated time %d, missing %d; rows after the stated time %d" % (
        name, len(r), last[0], abs(last[1] - ts), "after" if last[1] > ts else "before", len(due), len(missing), len(after)))
    if missing:
        ok = False
d = res[0] - res[1]
print("  last counters: tasks-db %d, tasks-files %d, difference %d (%s)" % (res[0], res[1], d, "one instant" if d in (0, 1) else "NOT one instant"))
if d not in (0, 1):
    ok = False
print("  DATA " + ("OK" if ok else "BAD"))
sys.exit(0 if ok else 1)
