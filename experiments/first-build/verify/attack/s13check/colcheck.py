# colcheck.py A B: for each table whose schema differs between two dumps made by dump.py, are
# B's rows exactly A's rows with columns appended, and what do the appended columns hold? Also
# prints, for the tables named volume in store_kind_revs, each row's name and its f5 and f6
# (backup_every, backup_keep) in both dumps.
import collections
import sys


def load(p):
    schema, rows = {}, collections.defaultdict(list)
    for line in open(p):
        line = line.rstrip("\n")
        if line.startswith("SCHEMA "):
            _, name, sql = line.split(" ", 2)
            schema[name] = sql
        elif line.startswith("TABLE "):
            rows[line.split(" ")[1]]
        else:
            t, r = line.split(" ", 1)
            rows[t].append(eval(r))
    return schema, rows


sa, ra = load(sys.argv[1])
sb, rb = load(sys.argv[2])
names = {}
for r in ra.get("store_kind_revs", []) + rb.get("store_kind_revs", []):
    names[r[0]] = r[3]
    names[r[1]] = r[3]
for t in sorted(sa):
    if t in sb and sa[t] != sb[t]:
        a, b = sorted(ra[t]), sorted(rb[t])
        na = len(a[0]) if a else 0
        extra = collections.Counter(tuple(r[na:]) for r in b)
        same = a == sorted(r[:na] for r in b)
        print("%s (%s): schema differs; %d rows; B's rows are A's with %d columns appended: %s; the appended values: %s" % (
            t, names.get(t[2:], "?"), len(a), (len(b[0]) - na) if b else 0, "yes" if same else "NO", dict(extra)))
        print("   A ends: %s" % sa[t][-60:])
        print("   B ends: %s" % sb[t][-90:])
cols = "id tenant name gen rev writer changeset log_index state source".split()
for t in sorted(ra):
    if t.startswith("k_") and names.get(t[2:]) == "volume":
        for which, rows in (("A", ra[t]), ("B", rb.get(t, []))):
            for r in sorted(rows, key=lambda r: (r[1], r[2])):
                print("volume %s %-8s tenant ..%s rev %s.%s log_index %s f4(backup)=%s f5(backup_every)=%s f6(backup_keep)=%s" % (
                    which, r[2], r[1][-4:], r[3], r[4], r[7], r[len(cols) + 3], r[len(cols) + 4], r[len(cols) + 5]))
