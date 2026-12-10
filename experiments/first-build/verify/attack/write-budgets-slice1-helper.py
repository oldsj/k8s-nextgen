"""Helper for verify/attack/write-budgets-slice1-attacks.sh: a free port, raw HTTP reads and
timing, the usage rows summed from `log read` by the plan's rule, and comparisons with the
store's rows and with the route's reply. Run with python3 -I. Standard library only."""
import http.client
import json
import random
import socket
import sqlite3
import statistics
import sys
import time
import uuid

FIXED = 1024
ZERO = "00000000-0000-0000-0000-000000000000"


def cmd_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    print(s.getsockname()[1])
    s.close()


def conn(addr):
    host, port = addr.rsplit(":", 1)
    return http.client.HTTPConnection(host, int(port), timeout=60)


def req(c, tok, path):
    c.putrequest("GET", path, skip_host=False, skip_accept_encoding=True)
    c.putheader("Authorization", "Bearer " + tok)
    c.endheaders()
    r = c.getresponse()
    return r.status, r.read().decode("utf-8", "replace")


def cmd_get(addr, tok, path):
    """Status, then the body's first 300 bytes on one line."""
    try:
        st, body = req(conn(addr), tok, path)
    except Exception as e:  # a path the client or the server will not carry
        print("ERR %s" % type(e).__name__)
        return
    print("%d %s" % (st, " ".join(body.split())[:300]))


def cmd_getfile(addr, tok, prefix, path):
    cmd_get(addr, tok, prefix + open(path).read().strip())


def cmd_time(addr, tok, n, *cases):
    """Interleaved, one connection: name, answers seen, median us, p90 us, the answer."""
    c = conn(addr)
    names = [x.split("=", 1)[0] for x in cases]
    qs = [x.split("=", 1)[1] for x in cases]
    times = {k: [] for k in names}
    seen = {}
    for _ in range(5):
        for q in qs:
            req(c, tok, q)
    for _ in range(int(n)):
        order = list(range(len(qs)))
        random.shuffle(order)
        for j in order:
            t0 = time.perf_counter_ns()
            st, body = req(c, tok, qs[j])
            times[names[j]].append((time.perf_counter_ns() - t0) / 1000)
            seen.setdefault(names[j], set()).add((st, body.strip()))
    for k in names:
        ts = sorted(times[k])
        a = "|".join("%d %s" % (st, b[:80]) for st, b in sorted(seen[k]))
        print("%s\t%d\t%.0f\t%.0f\t%s" % (k, len(seen[k]), statistics.median(ts), ts[int(len(ts) * 0.9)], a))


def ident(s):
    return str(uuid.UUID(s)) if s else ZERO


def blob(b):
    return str(uuid.UUID(bytes=bytes(b))) if b else ZERO


def rule(e, root):
    """The plan's rule (plans/write-budgets.md, decisions 2 to 4, slice 1), written apart from
    the store's: the tenant, the share and the actor an entry is charged to."""
    cs, ap, dec = e.get("cs"), e.get("ap"), e.get("dec")
    if cs is not None:
        t = ident(cs.get("t"))
        return (t if t != ZERO else root, "changes", ident(cs.get("agent") or cs.get("w")))
    if ap is not None:
        t = ident(ap.get("t"))
        return (t if t != ZERO else root, "changes", ident(ap.get("agent") or ap.get("w")))
    if dec is not None:
        t = ident(dec.get("t"))
        return (t if t != ZERO else root, "decisions", ident(dec.get("c")))
    rows = e.get("rows") or []
    return (root, "changes", ident(rows[0].get("w")) if rows else ZERO)


def db_rows(dbdir):
    db = sqlite3.connect(dbdir + "/state.db")
    root = blob(db.execute("SELECT root FROM store_info WHERE id = 1").fetchone()[0])
    applied = db.execute("SELECT applied_index FROM store_meta WHERE id = 1").fetchone()[0]
    failed = set(r[0] for r in db.execute("SELECT idx FROM store_failed_entries"))
    have = db.execute("SELECT count(*) FROM sqlite_schema WHERE name = 'store_usage'").fetchone()[0]
    rows, frm = {}, 0
    if have:
        frm = db.execute("SELECT idx FROM store_usage_from WHERE id = 1").fetchone()[0]
        for t, sh, a, n, b in db.execute("SELECT tenant, share, actor, entries, bytes FROM store_usage"):
            rows[(blob(t), sh, blob(a))] = (n, b)
    return root, applied, failed, frm, rows


def log_rows(logfile, root, applied, failed, frm):
    """The rows the log gives: every applied, not failed entry with a payload, from index frm."""
    want, by = {}, {}
    for line in open(logfile):
        o = json.loads(line)
        if "bytes" not in o or o["index"] > applied or o["index"] in failed or o["index"] < frm:
            continue
        k = rule(o["entry"], root)
        n, b = want.get(k, (0, 0))
        want[k] = (n + 1, b + o["bytes"] + FIXED)
        by.setdefault(k, []).append(o["index"])
    return want, by


def cmd_logsum(logfile, dbdir, frm_override=""):
    """Compare store_usage in a copy of the database with the sum over `log read`. frm_override
    "first" sums from the log's first payload instead of the index the store says it counts from."""
    root, applied, failed, frm, rows = db_rows(dbdir)
    want, by = log_rows(logfile, root, applied, failed, 0 if frm_override == "first" else frm)
    diff = []
    for k in sorted(set(want) | set(rows)):
        if want.get(k) != rows.get(k):
            diff.append("tenant %s share %s actor %s: the log gives %s, the store holds %s; the log's entries: %s"
                        % (k[0], k[1], k[2], want.get(k), rows.get(k), (by.get(k) or [])[:8]))
    n = sum(v[0] for v in want.values())
    b = sum(v[1] for v in want.values())
    head = "%d rows, %d entries, %d bytes from the log; counted from index %d, applied %d, failed entries %d" % (
        len(want), n, b, frm, applied, len(failed))
    if diff:
        print("DIFF " + head)
        for d in diff[:12]:
            print("  " + d)
    else:
        print("SAME " + head)


def cmd_kinds(logfile, dbdir):
    """What kinds of entry the log holds and where each is charged: type, share, whose tenant."""
    root, applied, failed, frm, rows = db_rows(dbdir)
    seen = {}
    for line in open(logfile):
        o = json.loads(line)
        if "bytes" not in o:
            continue
        e = o["entry"]
        t, sh, a = rule(e, root)
        extra = ""
        if e.get("cs") is not None and e["cs"].get("agent"):
            extra = "+agent"
        if e.get("cs") is not None and e["cs"].get("ap"):
            extra += "+approval"
        if e.get("dec") is not None and not e["dec"].get("target"):
            extra = "+notarget"
        k = "%s%s->%s/%s" % (e.get("type"), extra, "root" if t == root else "tenant", sh)
        seen[k] = seen.get(k, 0) + 1
    print(" ".join("%s=%d" % kv for kv in sorted(seen.items())))


def cmd_apicmp(usagejson, dbdir, mapfile):
    """The route's reply for the root against the store's rows: per tenant and share totals, and
    tenants with rows that the reply does not list. mapfile: lines of PATH ID."""
    root, applied, failed, frm, rows = db_rows(dbdir)
    paths = {}
    for line in open(mapfile):
        p, i = line.split()
        paths[ident(i)] = p
    paths[root] = "root"
    tot = {}
    for (t, sh, a), (n, b) in rows.items():
        x = tot.setdefault((t, sh), [0, 0])
        x[0] += n
        x[1] += b
    rep = json.load(open(usagejson))
    got = {}
    for t in rep["tenants"]:
        for s in t["shares"]:
            got[(t["tenant"], s["share"])] = [s["entries"], s["bytes"]]
    bad, unlisted = [], []
    for (t, sh), v in sorted(tot.items()):
        p = paths.get(t)
        if p is None:
            unlisted.append("%s (no path known to the script) %s %s" % (t, sh, v))
        elif (p, sh) not in got:
            unlisted.append("%s %s %s" % (p, sh, v))
        elif got[(p, sh)] != v:
            bad.append("%s %s: reply %s, rows %s" % (p, sh, got[(p, sh)], v))
    print("WRONG " + "; ".join(bad) if bad else "TOTALS-SAME %d tenant shares" % len(got))
    print("UNLISTED " + "; ".join(unlisted) if unlisted else "ALL-LISTED")


def cmd_field(path, key):
    d = json.load(open(path))
    for k in key.split("."):
        d = d[int(k)] if isinstance(d, list) else d[k]
    print(d)


def cmd_names(path):
    """Every tenant path and actor name a usage --json reply shows."""
    d = json.load(open(path))
    ts = [t["tenant"] + "(" + t["state"] + ")" for t in d["tenants"]]
    acts = sorted(set(a["actor"] for t in d["tenants"] for s in t["shares"] for a in s["heaviest"]))
    print("tenants: %s; actors: %s" % (" ".join(ts), " ".join(acts)))


def cmd_tenants(outdir, n, per):
    """n tenants t0000.. in changesets of per, and one changeset per tenant that puts a child."""
    n, per = int(n), int(per)
    for i in range(0, n, per):
        ch = [{"op": "put", "kind": "tenant", "name": "t%04d" % j, "fields": {"description": "attack"}}
              for j in range(i, min(n, i + per))]
        json.dump({"changes": ch}, open("%s/mk-%04d.json" % (outdir, i), "w"))
    json.dump({"changes": [{"op": "put", "kind": "tenant", "name": "k", "fields": {"description": "attack"}}]},
              open(outdir + "/kid.json", "w"))


if __name__ == "__main__":
    globals()["cmd_" + sys.argv[1]](*sys.argv[2:])
