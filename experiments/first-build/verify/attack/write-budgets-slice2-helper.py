"""Helper for write-budgets-slice2-attacks.sh. Standard library only; run with python3 -I.

  port                                  a free loopback port
  burst ADDR TOK TENANT PREFIX N        N workload puts at once, one name each; counts by answer
  flood ADDR TOK TENANT FILE SECS THREADS [REQID]   one changeset sent again and again; counts
                                        and rate. REQID: one request ID for all, or "new" for a
                                        made-up one each time
  post ADDR TOK TENANT FILE [REQID]     one apply; the status, the retry header, the body on a line
  levels                                usage --json on stdin: one line per budget
  rows DBDIR                            a copy of a stopped store's database: the level rows, the
                                        last index, the request rows, the failed entries
  bigcs PREFIX N                        a changeset of N child tenants, about 1.1 KB each
  flips CHILD N BASE                    N changesets, one a line, that set CHILD's write_budget
"""

import http.client
import json
import shutil
import socket
import sqlite3
import sys
import tempfile
import threading
import time
import uuid


def cmd_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    print(s.getsockname()[1])
    s.close()


def conn(addr):
    host, port = addr.rsplit(":", 1)
    return http.client.HTTPConnection(host, int(port), timeout=120)


def apply(c, tok, tenant, changeset, reqid=""):
    req = {"tenant": tenant, "changeset": changeset}
    if reqid:
        req["request_id"] = reqid
    body = json.dumps(req).encode()
    c.request("POST", "/v1/apply", body=body,
              headers={"Authorization": "Bearer " + tok, "Content-Type": "application/json"})
    r = c.getresponse()
    return r.status, r.getheader("Retry-After") or "", r.read().decode("utf-8", "replace")


def kind_of(status, text):
    """One word for an answer: ok, before (Q0102 before the queue), turn (Q0102 in the turn),
    Q0101, or the status."""
    if status == 200:
        return "ok"
    if "Q0102" in text:
        return "before" if "refused before its turn" in text else "turn"
    if "Q0101" in text:
        return "Q0101"
    if "P0701" in text:
        return "P0701"
    return str(status)


def wl(name):
    return {"changes": [{"op": "put", "kind": "workload", "name": name,
                         "fields": {"image": "docker.io/library/busybox:1.37"}}]}


def cmd_burst(addr, tok, tenant, prefix, n):
    n = int(n)
    gate = threading.Barrier(n)
    out = [None] * n

    def one(i):
        c = conn(addr)
        c.connect()
        gate.wait()
        try:
            st, _, text = apply(c, tok, tenant, wl("%s%d" % (prefix, i)))
            out[i] = kind_of(st, text)
        except Exception as e:
            out[i] = "ERR " + type(e).__name__

    ts = [threading.Thread(target=one, args=(i,)) for i in range(n)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    by = {}
    for o in out:
        by[o] = by.get(o, 0) + 1
    print(" ".join("%s=%d" % (k, by[k]) for k in sorted(by)))


def cmd_flood(addr, tok, tenant, path, secs, threads, reqid=""):
    cs = json.load(open(path))
    secs, threads = float(secs), int(threads)
    by = {}
    lock = threading.Lock()
    end = time.time() + secs

    def one():
        c = conn(addr)
        mine = {}
        while time.time() < end:
            try:
                rid = str(uuid.uuid4()) if reqid == "new" else reqid
                st, _, text = apply(c, tok, tenant, cs, rid)
                k = kind_of(st, text)
            except Exception as e:
                k = "ERR " + type(e).__name__
                c = conn(addr)
            mine[k] = mine.get(k, 0) + 1
        with lock:
            for k, v in mine.items():
                by[k] = by.get(k, 0) + v

    t0 = time.time()
    ts = [threading.Thread(target=one) for _ in range(threads)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    total = sum(by.values())
    print("total=%d rate=%d/s %s" % (total, total / (time.time() - t0), " ".join("%s=%d" % (k, by[k]) for k in sorted(by))))


def cmd_post(addr, tok, tenant, path, reqid=""):
    st, retry, text = apply(conn(addr), tok, tenant, json.load(open(path)), reqid)
    print("%d retry-after=%s %s" % (st, retry or "-", " ".join(text.split())[:400]))


def cmd_levels():
    d = json.load(sys.stdin)
    for t in d.get("tenants") or []:
        for b in t.get("budgets") or []:
            print("%s rate=%d level=%d above_in_ms=%d running=%d" % (t["tenant"], b["rate"], b["level"], b["above_in_ms"], b["running"]))


def cmd_rows(dbdir):
    tmp = tempfile.mkdtemp()
    try:
        for suffix in ("", "-wal", "-shm"):
            try:
                shutil.copy(dbdir + "/state.db" + suffix, tmp + "/state.db" + suffix)
            except FileNotFoundError:
                pass
        db = sqlite3.connect(tmp + "/state.db")
        tables = [r[0] for r in db.execute("SELECT name FROM sqlite_schema WHERE type = 'table'")]
        if "store_budget" not in tables:
            print("no store_budget table in the database")
        else:
            for t, rate, level, running in db.execute("SELECT hex(tenant), rate, level, running FROM store_budget WHERE share = 'changes' ORDER BY tenant"):
                print("level %s rate=%d level=%d running=%d" % (t.lower(), rate, level, running))
        print("last %d" % db.execute("SELECT coalesce(max(idx), 0) FROM store_log").fetchone()[0])
        for name in ("store_requests", "store_failed_entries"):
            if name in tables:
                print("%s %d" % (name, db.execute("SELECT count(*) FROM " + name).fetchone()[0]))
        db.close()
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def cmd_bigcs(prefix, n):
    print(json.dumps({"changes": [{"op": "put", "kind": "tenant", "name": "%s%d" % (prefix, i),
                                   "fields": {"description": "x" * 1000}} for i in range(int(n))]}))


def cmd_flips(child, n, base):
    for i in range(int(n)):
        print(json.dumps({"changes": [{"op": "put", "kind": "tenant", "name": child,
                                       "fields": {"description": "attack", "write_budget": int(base) + i % 2}}]}))


if __name__ == "__main__":
    globals()["cmd_" + sys.argv[1]](*sys.argv[2:])
