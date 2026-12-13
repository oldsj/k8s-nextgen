# diffdump.py A B [LIMIT]: two dumps made by dump.py, compared table by table. For each table
# that differs: how many rows are only in A and only in B, and up to LIMIT of each, cut to 300
# characters. Schema lines that differ are printed whole. Exit 0 always: it reports.
import collections
import sys

a, b = sys.argv[1], sys.argv[2]
limit = int(sys.argv[3]) if len(sys.argv) > 3 else 4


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
            rows[t].append(r)
    return schema, rows


sa, ra = load(a)
sb, rb = load(b)
# A kind's table is k_HEX and its history h_HEX, HEX a kind's or a kind revision's identity:
# name each from store_kind_revs (id, kind, tenant, name, n, def, log_index).
names = {}
for r in ra.get("store_kind_revs", []) + rb.get("store_kind_revs", []):
    try:
        t = eval(r)
        names[t[0]] = t[3]
        names[t[1]] = t[3]
    except Exception:
        pass


def label(t):
    return "%s (%s%s)" % (t, "history of " if t.startswith("h_") else "", names[t[2:]]) if t[2:] in names else t


for name in sorted(set(sa) | set(sb)):
    if sa.get(name) != sb.get(name):
        print("SCHEMA %s\n   A: %s\n   B: %s" % (name, (sa.get(name) or "(absent)")[:700], (sb.get(name) or "(absent)")[:700]))
same = 0
for t in sorted(set(ra) | set(rb)):
    ca, cb = collections.Counter(ra.get(t, [])), collections.Counter(rb.get(t, []))
    only_a, only_b = list((ca - cb).elements()), list((cb - ca).elements())
    if not only_a and not only_b:
        same += 1
        continue
    print("TABLE %s: %d rows in A, %d in B; %d only in A, %d only in B" % (label(t), len(ra.get(t, [])), len(rb.get(t, [])), len(only_a), len(only_b)))
    for r in only_a[:limit]:
        print("   -A %s" % r[:300])
    for r in only_b[:limit]:
        print("   +B %s" % r[:300])
print("%d tables the same, of %d" % (same, len(set(ra) | set(rb))))
