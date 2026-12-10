"""Helper for verify/attack/referrers-attacks.sh: raw HTTP reads, timing, JSON sets and the
generated objects of the set case. Run with python3 -I. Standard library only."""
import http.client
import json
import random
import statistics
import sys
import time


def conn(addr):
    host, port = addr.rsplit(":", 1)
    return http.client.HTTPConnection(host, int(port), timeout=30)


def req(c, tok, query):
    c.request("GET", "/v1/referrers?" + query, headers={"Authorization": "Bearer " + tok})
    r = c.getresponse()
    return r.status, r.read().decode("utf-8", "replace")


def cmd_get(addr, tok, query):
    st, body = req(conn(addr), tok, query)
    print(st)
    print(body.strip()[:400])


def cmd_time(addr, tok, n, *cases):
    """Interleaved: each round asks every case once. Prints name, status, body, median us, p90 us."""
    c = conn(addr)
    names = [x.split("=", 1)[0] for x in cases]
    qs = [x.split("=", 1)[1] for x in cases]
    times = {k: [] for k in names}
    seen = {}
    for _ in range(5):
        for q in qs:
            req(c, tok, q)
    for i in range(int(n)):
        order = list(range(len(qs)))
        random.shuffle(order)
        for j in order:
            t0 = time.perf_counter_ns()
            st, body = req(c, tok, qs[j])
            times[names[j]].append((time.perf_counter_ns() - t0) / 1000)
            seen.setdefault(names[j], set()).add((st, body.strip()))
    for k in names:
        ts = sorted(times[k])
        p90 = ts[int(len(ts) * 0.9)]
        answers = seen[k]
        a = "|".join("%d %s" % (st, b[:90]) for st, b in sorted(answers))
        print("%s\t%d answers\t%.0f\t%.0f\t%s" % (k, len(answers), statistics.median(ts), p90, a))


def cmd_obj(addr, tok, oid):
    """GET /v1/object?id=ID as the route returns it: what get reads."""
    c = conn(addr)
    c.request("GET", "/v1/object?id=" + oid, headers={"Authorization": "Bearer " + tok})
    print(c.getresponse().read().decode())


def cmd_getfile(addr, tok, prefix, path):
    """cmd_get with the rest of the query read from a file: a value past the argument limit."""
    cmd_get(addr, tok, prefix + open(path).read())


def cmd_refset(path):
    """A referrers --json reply as lines: KIND NAME ID THROUGH EFFECT."""
    d = json.load(open(path))
    for r in d["referrers"]:
        print(r["kind"], r["name"], r["id"], r["through"], r["effect"])


def cmd_field(path, key):
    d = json.load(open(path))
    for k in key.split("."):
        d = d[k]
    print(d)


def cmd_getrefs(target, *paths):
    """From get --json of each referrer: KIND NAME ID FIELD[POS] for each ref to target."""
    for p in paths:
        d = json.load(open(p))
        for r in d.get("refs") or []:
            if r.get("target") == target:
                print(d["kind"], d["name"], d["id"], "%s[%d]" % (r["field"], r["pos"]))


def cmd_gen(outdir, seed):
    rnd = random.Random(int(seed))
    T = ["t%02d" % i for i in range(1, 21)]
    img = "docker.io/library/busybox:1.37"
    model = []  # (kind, name, through, effect, target)
    targets = [{"op": "put", "kind": "workload", "name": t, "fields": {"image": img}} for t in T]
    ch = []
    for i, t in enumerate(T, 1):
        ch.append({"op": "put", "kind": "check", "name": "k%02d" % i, "fields": {"target": t}})
        model.append(["check", "k%02d" % i, "target[0]", "refuses", t])
    rk = {}
    for i in range(1, 21):
        t = rnd.choice(T)
        rk[i] = t
        ch.append({"op": "put", "kind": "check", "name": "rk%02d" % i, "fields": {"target": t}})
        model.append(["check", "rk%02d" % i, "target[0]", "refuses", t])
    for i in range(1, 16):
        calls = rnd.sample(T, rnd.randint(1, 4))
        ch.append({"op": "put", "kind": "workload", "name": "w%02d" % i, "fields": {"image": img, "calls": calls}})
        for p, t in enumerate(calls):
            model.append(["workload", "w%02d" % i, "calls[%d]" % p, "refuses", t])
    for i in range(1, 11):
        a, b = (T[0], T[0]) if i == 1 else (rnd.choice(T), rnd.choice(T))
        ch.append({"op": "put", "kind": "dual", "name": "d%02d" % i, "fields": {"a": a, "b": b}})
        model.append(["dual", "d%02d" % i, "a[0]", "refuses", a])
        model.append(["dual", "d%02d" % i, "b[0]", "refuses", b])
    for i in range(1, 6):
        many = rnd.sample(T, rnd.randint(1, 5))
        ch.append({"op": "put", "kind": "many", "name": "m%02d" % i, "fields": {"many": many}})
        for p, t in enumerate(many):
            model.append(["many", "m%02d" % i, "many[%d]" % p, "refuses", t])
    json.dump({"changes": targets}, open(outdir + "/c3-targets.json", "w"))
    json.dump({"changes": ch}, open(outdir + "/c3-refs.json", "w"))
    # The changes: w01 retiring (deleted by the script with its node stopped), rk01 retired,
    # w02's calls removed, rk02 pointed elsewhere.
    new = rnd.choice([t for t in T if t != rk[2]])
    change = [{"op": "delete", "kind": "check", "name": "rk01"},
              {"op": "put", "kind": "workload", "name": "w02", "fields": {"image": img, "calls": []}},
              {"op": "put", "kind": "check", "name": "rk02", "fields": {"target": new}}]
    json.dump({"changes": change}, open(outdir + "/c3-change.json", "w"))
    m2 = []
    for k, n, th, e, t in model:
        if n in ("rk01", "w02"):
            continue
        if n == "rk02":
            t = new
        if n == "w01":
            e = "waits"
        m2.append([k, n, th, e, t])
    with open(outdir + "/c3-model", "w") as f:
        for k, n, th, e, t in m2:
            f.write("%s %s %s %s %s\n" % (t, k, n, th, e))


def cmd_valid(*paths):
    bad = 0
    for p in paths:
        try:
            json.load(open(p))
        except Exception as e:
            bad += 1
            print("invalid", p, e)
    print("checked %d, invalid %d" % (len(paths), bad))


if __name__ == "__main__":
    globals()["cmd_" + sys.argv[1]](*sys.argv[2:])
