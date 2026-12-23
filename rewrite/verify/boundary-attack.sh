#!/usr/bin/env bash
# The verifier's attacks on the tenant boundary, beyond scripts/boundary.sh. Kept as run.
#
# Usage: NGD=path/to/ngd verify/boundary-attack.sh   (a test build: --features plain-listener)
#
# Starts ngd on the memory store on a free port from 27700 to 27799 and tries, each printed
# as "ok", "FAIL" (the claim broke), "known" (a finding that the design states and accepts, with
# its reason and its remedy) or "note" (printed for the report, not judged):
#
#   A. a request ID used in one tenant, sent by another tenant's token;
#   B. whether a plan says if a root object exists, through a reference to a root-only kind,
#      and whether a tenant sees the root make the object its reference waits for;
#   C. what a quota above the line has left, found by plans from below: known and open for a
#      tenant with no quota of its own (ADR 0022), and tried again with one;
#   D. what a spent write budget above the line says;
#   E. a kind declared in one tenant, used from its sibling;
#   F. an approval of one tenant applied by another;
#   G. a reader on every write route;
#   H. a child's token on its sibling;
#   I. one person with two lines of different roles;
#   J. forms of the Authorization header;
#   K. a query that names two tenants;
#   L. a tenant deleted and made again under a token's line.
set -u
die() {
	echo "boundary-attack.sh: $*" >&2
	exit 1
}
[ -n "${NGD:-}" ] && [ -x "$NGD" ] || die "NGD must name the built ngd"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/ngattack.XXXXXX")
PID=""
cleanup() {
	if [ -n "$PID" ]; then
		kill "$PID" 2>/dev/null
		wait "$PID" 2>/dev/null
	fi
	rm -rf "$WORK"
}
trap cleanup EXIT
TOKENS=$WORK/tokens
: >"$TOKENS"
chmod 600 "$TOKENS"
ROOT_TOKEN=$("$NGD" token add "$TOKENS" probe-root admin root never | tail -1) || die "ngd token add"
PORT=""
for p in $(seq 27700 27799); do
	if ! (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null; then
		PORT=$p
		break
	fi
done
[ -n "$PORT" ] || die "no free port"
"$NGD" --store memory --listen "127.0.0.1:$PORT" --tokens "$TOKENS" --plain >"$WORK/ngd.out" 2>"$WORK/ngd.err" &
PID=$!
for _ in $(seq 1 100); do
	grep -q 'listening' "$WORK/ngd.out" 2>/dev/null && break
	kill -0 "$PID" 2>/dev/null || die "ngd exited: $(cat "$WORK/ngd.err")"
	sleep 0.1
done
grep -q 'listening' "$WORK/ngd.out" || die "ngd did not start"

PORT="$PORT" ROOT_TOKEN="$ROOT_TOKEN" NGD="$NGD" TOKENS="$TOKENS" python3 -I - <<'PY'
import http.client, json, os, subprocess, sys, urllib.parse, uuid

PORT, NGD, TOKENS = int(os.environ["PORT"]), os.environ["NGD"], os.environ["TOKENS"]
ROOT = os.environ["ROOT_TOKEN"]
failed = []
IMG = "docker.io/library/busybox:1.37"


def raw(headers, method, path, query=None, body=None):
    """headers: a list of (name, value), sent in order, duplicates kept."""
    url = path + ("?" + (query if isinstance(query, str) else urllib.parse.urlencode(query)) if query else "")
    data = None if body is None else json.dumps(body).encode()
    c = http.client.HTTPConnection("127.0.0.1", PORT, timeout=30)
    c.putrequest(method, url)
    for k, v in headers:
        c.putheader(k, v)
    if data is not None:
        c.putheader("Content-Type", "application/json")
        c.putheader("Content-Length", str(len(data)))
    c.endheaders(data)
    r = c.getresponse()
    out = (r.status, r.read(), {k.lower(): v for k, v in r.getheaders() if k.lower() != "date"})
    c.close()
    return out


def call(token, method, path, query=None, body=None):
    return raw([("Authorization", "Bearer " + token)], method, path, query, body)


def ok(token, method, path, query=None, body=None):
    st, b, _ = call(token, method, path, query, body)
    if st != 200:
        sys.exit(f"setup {method} {path} {query} {body}: {st} {b[:400]!r}")
    return json.loads(b)


def apply(token, tenant, changes, **more):
    return call(token, "POST", "/v1/apply", body=dict({"tenant": tenant, "changeset": {"changes": changes}}, **more))


def plan(token, tenant, changes):
    return call(token, "POST", "/v1/plan", body={"tenant": tenant, "changeset": {"changes": changes}})


def put(kind, name, **fields):
    return {"op": "put", "kind": kind, "name": name, "fields": fields}


def token(person, role, tenant, expires="never"):
    out = subprocess.run([NGD, "token", "add", TOKENS, person, role, tenant, expires], capture_output=True, text=True, check=True)
    return out.stdout.strip().splitlines()[-1]


def check(name, good, detail=""):
    print(("ok   " if good else "FAIL ") + name + (f": {detail}" if detail and not good else ""))
    if not good:
        failed.append(name)


def note(name, detail):
    print("note " + name + ": " + str(detail))


def known(name, found, detail):
    """An open channel the design accepts. One no longer found is said too: the pages that state it are then wrong."""
    print(("known " if found else "note GONE ") + name + ": " + detail)


def same(name, a, b):
    check(name, a == b, f"{a[0]} {a[1][:240]!r} / {b[0]} {b[1][:240]!r}")


def setup(token_, tenant, changes):
    st, b, _ = apply(token_, tenant, changes)
    if st != 200:
        sys.exit(f"setup apply {tenant} {changes}: {st} {b[:400]!r}")
    return json.loads(b)


setup(ROOT, "root", [put("tenant", "pa"), put("tenant", "pb")])
setup(ROOT, "root/pa", [put("tenant", "kid"), put("tenant", "kid2")])
alice, bob = token("probe-alice", "admin", "root/pa"), token("probe-bob", "admin", "root/pb")
kim, kay = token("probe-kim", "admin", "root/pa/kid"), token("probe-kay", "admin", "root/pa/kid2")
rex = token("probe-rex", "reader", "root/pa")
wa = setup(alice, "root/pa", [put("workload", "w", image=IMG, memory=33554432)])
wb = setup(bob, "root/pb", [put("workload", "w", image=IMG, memory=33554432)])
setup(kay, "root/pa/kid2", [put("workload", "w", image=IMG, memory=33554432)])
id_b = wb["objects"][0]["id"]
want403 = apply(alice, "root/pb", [put("workload", "x", image=IMG)])
check("sanity: apply on the sibling is 403 A0101", want403[0] == 403 and b"A0101" in want403[1], str(want403[:2]))

print("== A. request IDs across tenants")
X = str(uuid.uuid4())
a1 = apply(alice, "root/pa", [put("workload", "ra", image=IMG, memory=33554432)], request_id=X)
check("A1 alice applies under request ID X", a1[0] == 200, str(a1[:2]))
b1 = apply(bob, "root/pb", [put("workload", "rb", image=IMG, memory=33554432)], request_id=X)
note("A2 bob applies other content under alice's X", (b1[0], b1[1][:300]))
check("A2 bob under alice's X: his own write, not a replay, not refused", b1[0] == 200 and b"replayed" not in b1[1] and b'"rb"' in b1[1], str(b1[:2]))
b2 = apply(bob, "root/pa", [put("workload", "ra", image=IMG, memory=33554432)], request_id=X)
b3 = apply(bob, "root/pa", [put("workload", "ra", image=IMG, memory=33554432)], request_id=str(uuid.uuid4()))
same("A3 bob replays alice's exact request: same refusal as under a fresh ID", b2, b3)
same("A3 and that refusal is the plain 403", b2, want403)
a2 = apply(alice, "root/pa", [put("workload", "ra", image=IMG, memory=33554432)], request_id=X)
check("A4 alice's own replay is hers", a2[0] == 200 and b"replayed" in a2[1] and b'"ra"' in a2[1], str(a2[:2]))
# The same person with a second line elsewhere replays a request made under the first line.
dual_kid = token("probe-dual", "admin", "root/pa/kid")
dual_pb = token("probe-dual", "reader", "root/pb")
Y = str(uuid.uuid4())
d1 = apply(dual_kid, "root/pa/kid", [put("workload", "dy", image=IMG, memory=33554432)], request_id=Y)
check("A5 a person's kid line applies under Y", d1[0] == 200, str(d1[:2]))
d2 = apply(dual_pb, "root/pa/kid", [put("workload", "dy", image=IMG, memory=33554432)], request_id=Y)
same("A5 the same person's other line replays Y: plain 403, not the stored reply", d2, want403)

print("== B. a root object's existence through a reference")
setup(ROOT, "root", [put("gateway", "edge", node="fake-node", address="192.0.2.10"), put("domain", "names", domain="example.net")])
def route_plan(tok, tenant, gw):
    return plan(tok, tenant, [put("workload", "api", image=IMG, memory=33554432, ports=[{"port": 8080}]),
                              put("route", "api", host="api.example.net", to="api", port=8080, who="public", gateway=gw)])
p_yes, p_no = route_plan(alice, "root/pa", "edge"), route_plan(alice, "root/pa", "edgx")
def gwref(p):
    return [r for r in json.loads(p[1]).get("references", []) if r.get("field") == "gateway"]
note("B1 plan, gateway that exists in the root", gwref(p_yes))
note("B1 plan, gateway that does not exist", gwref(p_no))
strip = lambda p, name: {k: v for k, v in json.loads(p[1].replace(name, b"NAME")).items() if k not in ("read_at", "diff_hash")}
check("B1 a plan answers the same whether the root's gateway exists", strip(p_yes, b"edge") == strip(p_no, b"edgx"),
      f"{gwref(p_yes)} / {gwref(p_no)}")
# The same through a kind the tenant declares itself, for a root-only kind it has no field for.
setup(ROOT, "root", [put("domain", "dom-yes", domain="example.com", dns="rfc2136", dns_server="127.0.0.1:1", dns_key_name="k", credential="dns",
                         directory="https://127.0.0.1:1/directory")])
setup(alice, "root/pa", [put("kind", "domptr", **{"class": "declared", "fields": [{"name": "d", "type": {"base": "ref", "ref": "domain"}},
                                                                                  {"name": "n", "type": {"base": "ref", "ref": "node"}}]})])
q_yes, q_no = plan(alice, "root/pa", [put("domptr", "p", d="dom-yes")]), plan(alice, "root/pa", [put("domptr", "p", d="dom-noo")])
note("B2 plan, own kind, domain that exists in the root", json.loads(q_yes[1]).get("references"))
note("B2 plan, own kind, domain that does not exist", json.loads(q_no[1]).get("references"))
check("B2 a plan through a tenant's own kind answers the same whether the root's domain exists", strip(q_yes, b"dom-yes") == strip(q_no, b"dom-noo"))
# A reference that waits, then the root makes its target: does the tenant see that happen?
setup(alice, "root/pa", [put("domptr", "waits", d="later-dom")])
def views():
    o = call(alice, "GET", "/v1/object", {"tenant": "root/pa", "kind": "domptr", "name": "waits"})
    h = call(alice, "GET", "/v1/history", {"tenant": "root/pa", "kind": "domptr", "name": "waits"})
    r = plan(alice, "root/pa", [put("domptr", "waits", d="later-dom")])
    return o[1], h[1], json.dumps({k: v for k, v in json.loads(r[1]).items() if k != "read_at"})
before = views()
idx0 = json.loads(call(alice, "GET", "/v1/kinds", {"tenant": "root/pa"})[1])["index"]
setup(ROOT, "root", [put("domain", "later-dom", domain="later.example.com", dns="rfc2136", dns_server="127.0.0.1:1", dns_key_name="k", credential="dns",
                         directory="https://127.0.0.1:1/directory")])
after = views()
check("B3 the tenant's object reads the same after the root makes its reference's target", before[0] == after[0], f"{before[0][:600]!r} / {after[0][:600]!r}")
check("B3 its history reads the same", before[1] == after[1], f"{before[1][-400:]!r} / {after[1][-400:]!r}")
check("B3 a plan of the same put reads the same", before[2] == after[2], f"{before[2][:500]} / {after[2][:500]}")
d = call(alice, "GET", "/v1/diff", {"tenant": "root/pa", "from": idx0})
check("B3 the tenant's diff over the root's write is empty", d[0] == 200 and json.loads(d[1]).get("objects") == [], str(d[:2])[:400])

print("== C. a quota above the line, sounded by plans from below")
setup(ROOT, "root", [put("tenant", "qa")])
setup(ROOT, "root/qa", [put("tenant", "k1"), put("tenant", "k2")])
qk1, qk2 = token("probe-qk1", "admin", "root/qa/k1"), token("probe-qk2", "admin", "root/qa/k2")
setup(ROOT, "root/qa", [put("workload", "w", image=IMG, memory=100000000)])
setup(qk2, "root/qa/k2", [put("workload", "w", image=IMG, memory=50000000)])
setup(ROOT, "root", [put("tenant", "qa", memory=300000000)])
def left():
    lo, hi, n, msg = 0, 2000000000, 0, ""
    while hi - lo > 1:
        mid = (lo + hi) // 2
        st, b, _ = plan(qk1, "root/qa/k1", [put("workload", "probe", image=IMG, memory=mid)])
        n += 1
        if b"Q0201" in b:
            hi, msg = mid, json.loads(b)["rejections"][0]["message"]
        else:
            lo = mid
    return lo, n, msg
l1 = left()
note("C1 the largest memory a plan in root/qa/k1 is not refused for", f"{l1[0]} bytes after {l1[1]} plans; refusal: {l1[2]}")
setup(qk2, "root/qa/k2", [put("workload", "w2", image=IMG, memory=40000001)])
l2 = left()
note("C1 after the sibling root/qa/k2 adds a workload of 40000001", f"{l2[0]} bytes")
known("C1 a tenant with no quota of its own reads a sibling's memory to the byte through plans", l1[0] - l2[0] == 40000001,
      f"{l1[0]} - {l2[0]} = {l1[0] - l2[0]}. Open, and accepted: both draw on the quota of root/qa, so what one takes the other cannot have, and a "
      "refusal has to say so (PLAN.md, section 4; ADR 0022, 'How full a quota above is'). The plan that makes such a tenant warns of it (W0204). "
      "The remedy is a quota of the tenant's own, tried next and in scripts/boundary.sh, section 5")
setup(ROOT, "root/qa", [put("tenant", "k1", memory=70000000)])
l3 = left()
setup(qk2, "root/qa/k2", [put("workload", "w3", image=IMG, memory=33554433)])
l4 = left()
check("C1 with a quota of its own the tenant finds that quota and nothing of its sibling's", l3[0] == l4[0] == 70000000, f"{l3[0]} before the sibling's write, {l4[0]} after")
cs_k1 = call(qk1, "GET", "/v1/changesets", {"tenant": "root/qa/k1"})
note("C1 writes the sounding made in root/qa/k1", cs_k1[1][:80])

print("== D. a spent write budget above the line")
setup(ROOT, "root", [put("tenant", "ba")])
setup(ROOT, "root/ba", [put("tenant", "kid")])
bk = token("probe-bk", "admin", "root/ba/kid")
setup(ROOT, "root", [put("tenant", "ba", write_budget=10)])
msgs = []
for i in range(6):
    st, b, h = apply(bk, "root/ba/kid", [put("workload", f"w{i}", image=IMG, memory=33554432)])
    msgs.append((st, b[:300], h.get("retry-after")))
    if st == 429:
        break
note("D1 the kid's writes under the parent's budget", msgs[-1])
check("D1 the refusal does not name the tenant above the line", msgs[-1][0] != 429 or b"root/ba " not in msgs[-1][1], str(msgs[-1]))
check("D1 a refusal was reached", msgs[-1][0] == 429, str(msgs))

print("== E. a kind of one tenant, from its sibling")
setup(alice, "root/pa", [put("kind", "gadget", **{"class": "declared", "fields": [{"name": "s", "type": {"base": "string", "max_len": 10}}]})])
setup(alice, "root/pa", [put("gadget", "g1", s="x")])
e1, e2 = plan(bob, "root/pb", [put("gadget", "g1", s="x")]), plan(bob, "root/pb", [put("gadgex", "g1", s="x")])
check("E1 bob's plan with alice's kind equals one with a kind that exists nowhere", strip(e1, b"gadget") == strip(e2, b"gadgex"), f"{e1[1][:300]!r} / {e2[1][:300]!r}")
e3, e4 = (call(bob, "GET", "/v1/objects", {"tenant": "root/pb", "kind": k}) for k in ("gadget", "gadgex"))
same("E2 bob lists alice's kind in his tenant: equals a kind that exists nowhere", e3, e4)
kinds_b = call(bob, "GET", "/v1/kinds", {"tenant": "root/pb"})
check("E3 bob's kinds do not hold alice's", b"gadget" not in kinds_b[1] and b"domptr" not in kinds_b[1])
kdef = {"class": "declared", "fields": [{"name": "s", "type": {"base": "string", "max_len": 10}}]}
e5, e6 = plan(bob, "root/pb", [put("kind", "gadget", **kdef)]), plan(bob, "root/pb", [put("kind", "gadgex", **kdef)])
check("E4 bob declares a kind of alice's name: planned as any new name", strip(e5, b"gadget") == strip(e6, b"gadgex"), f"{e5[1][:300]!r} / {e6[1][:300]!r}")
kid_kinds = json.loads(call(kim, "GET", "/v1/kinds", {"tenant": "root/pa/kid"})[1])
note("E5 the child sees its parent's kinds (by the ADR)", [(k["name"], k["tenant"]) for k in kid_kinds["kinds"] if k["tenant"] != "root"])

print("== F. an approval of one tenant, applied from another")
ap = ok(bob, "POST", "/v1/approve", body={"tenant": "root/pb", "changeset": {"changes": [put("workload", "apw", image=IMG, memory=33554432)]}})
f1 = call(alice, "POST", "/v1/apply", body={"tenant": "root/pa", "approval": ap["approval"]})
missing = "00000000-0000-7000-8000-000000000001"
f2 = call(alice, "POST", "/v1/apply", body={"tenant": "root/pa", "approval": missing})
check("F1 bob's approval in alice's tenant equals a missing approval", (f1[0], f1[1].replace(ap["approval"].encode(), b"ID"), f1[2]) == (f2[0], f2[1].replace(missing.encode(), b"ID"), f2[2]),
      f"{f1[:2]} / {f2[:2]}")
f3 = call(alice, "POST", "/v1/apply", body={"tenant": "root/pb", "approval": ap["approval"]})
same("F2 bob's approval applied to bob's tenant by alice: the plain 403", f3, want403)
ob = call(ROOT, "GET", "/v1/objects", {"tenant": "root/pa", "kind": "workload"})
check("F3 nothing of the approval written in alice's tenant", b"apw" not in ob[1])

print("== G. a reader on every write route")
cs = {"changes": [put("workload", "rx", image=IMG, memory=33554432)]}
own = call(rex, "GET", "/v1/objects", {"tenant": "root/pa", "kind": "workload"})
check("G0 the reader reads its tenant", own[0] == 200)
for tenant in ["root/pa", "root/pa/kid", "root/pb", "root/pb-nosuch", "root"]:
    for path in ["/v1/apply", "/v1/plan", "/v1/approve"]:
        same(f"G1 reader {path} on {tenant}: the plain 403", call(rex, "POST", path, body={"tenant": tenant, "changeset": cs}), want403)
    same(f"G1 reader secret set on {tenant}: the plain 403",
         call(rex, "POST", "/v1/secret/apply", body={"tenant": tenant, "name": "s", "request_id": str(uuid.uuid4()), "generate": ["password"]}), want403)
g_del = call(rex, "POST", "/v1/apply", body={"tenant": "root/pa", "changeset": {"changes": [{"op": "delete", "kind": "workload", "name": "w"}]}})
same("G2 reader delete of an object that exists: the plain 403", g_del, want403)
g_ap = call(rex, "POST", "/v1/apply", body={"tenant": "root/pa", "approval": missing})
same("G3 reader apply of an approval: the plain 403", g_ap, want403)
ops = [("POST", "/v1/snapshot"), ("POST", "/v1/restore/live"), ("POST", "/v1/node/remove"), ("POST", "/v1/volume/replace"), ("POST", "/v1/secret/adopt/plan"),
       ("GET", "/v1/controllers"), ("GET", "/v1/status")]
for m, pth in ops:
    r1, r2 = call(rex, m, pth), call(alice, m, pth)
    check(f"G4 {pth}: 403 to a tenant's reader and admin", r1[0] == 403 and r2[0] == 403, f"{r1[:2]} {r2[:2]}")
rows = json.loads(call(ROOT, "GET", "/v1/objects", {"tenant": "root/pa", "kind": "workload"})[1])
check("G5 the reader wrote nothing", "rx" not in [r["name"] for r in rows] and "w" in [r["name"] for r in rows])

print("== H. a child's token on its sibling and its parent")
for path, q in [("/v1/objects", {"kind": "workload"}), ("/v1/object", {"kind": "workload", "name": "w"}), ("/v1/usage", {}), ("/v1/changesets", {}), ("/v1/secret/list", {})]:
    same(f"H1 kim reads {path} of root/pa/kid2: equals a missing sibling", call(kim, "GET", path, dict(q, tenant="root/pa/kid2")), call(kim, "GET", path, dict(q, tenant="root/pa/kid9")))
    same(f"H1 kim reads {path} of root/pa: equals a missing sibling", call(kim, "GET", path, dict(q, tenant="root/pa")), call(kim, "GET", path, dict(q, tenant="root/pa/kid9")))
same("H2 kim writes root/pa/kid2: the plain 403", apply(kim, "root/pa/kid2", [put("workload", "x", image=IMG)]), want403)
same("H2 kim writes a missing sibling: the plain 403", apply(kim, "root/pa/kid9", [put("workload", "x", image=IMG)]), want403)
u = json.loads(call(kim, "GET", "/v1/usage", {"tenant": "root/pa/kid"})[1])
check("H3 kim's usage names only its own tenant", [t["tenant"] for t in u["tenants"]] == ["root/pa/kid"], str(u)[:300])

print("== I. one person, two lines")
same("I1 the kid-admin line reads root/pb (where the person is a reader by another line): hidden", call(dual_kid, "GET", "/v1/objects", {"tenant": "root/pb", "kind": "workload"}),
     call(dual_kid, "GET", "/v1/objects", {"tenant": "root/pb-nosuch", "kind": "workload"}))
check("I2 the pb-reader line reads root/pb", call(dual_pb, "GET", "/v1/objects", {"tenant": "root/pb", "kind": "workload"})[0] == 200)
same("I3 the pb-reader line writes root/pb: the plain 403", apply(dual_pb, "root/pb", [put("workload", "x", image=IMG)]), want403)
same("I4 the pb-reader line reads root/pa/kid: hidden", call(dual_pb, "GET", "/v1/objects", {"tenant": "root/pa/kid", "kind": "workload"}),
     call(dual_pb, "GET", "/v1/objects", {"tenant": "root/pa/kid-nosuch", "kind": "workload"}))
two_admin = token("probe-two", "admin", "root/pa")
two_reader = token("probe-two", "reader", "root/pa/kid")
same("I5 a reader line below the person's admin line writes: the plain 403", apply(two_reader, "root/pa/kid", [put("workload", "x", image=IMG)]), want403)
same("I6 that reader line reads above itself: hidden", call(two_reader, "GET", "/v1/objects", {"tenant": "root/pa", "kind": "workload"}),
     call(two_reader, "GET", "/v1/objects", {"tenant": "root/pa-nosuch", "kind": "workload"}))
check("I7 the admin line writes below itself", apply(two_admin, "root/pa/kid", [put("workload", "two", image=IMG, memory=33554432)])[0] == 200)
# The admin line goes; the reader line must not keep its role.
subprocess.run([NGD, "token", "remove", TOKENS, two_admin], check=True)
same("I8 with the admin line removed, the reader line still cannot write", apply(two_reader, "root/pa/kid", [put("workload", "x", image=IMG)]), want403)
check("I8 and still reads its own line", call(two_reader, "GET", "/v1/objects", {"tenant": "root/pa/kid", "kind": "workload"})[0] == 200)
# The reverse: a reader line above, an admin line below; the reader line goes.
rev_reader = token("probe-rev", "reader", "root/pa")
rev_admin = token("probe-rev", "admin", "root/pa/kid")
same("I9 the reader line above cannot write below, though the person is admin there", apply(rev_reader, "root/pa/kid", [put("workload", "x", image=IMG)]), want403)
same("I9 the admin line below cannot read above, though the person is a reader there", call(rev_admin, "GET", "/v1/objects", {"tenant": "root/pa", "kind": "workload"}),
     call(rev_admin, "GET", "/v1/objects", {"tenant": "root/pa-nosuch", "kind": "workload"}))

print("== J. forms of the Authorization header")
q = {"tenant": "root/pa", "kind": "workload"}
def st(headers, query=q):
    return raw(headers, "GET", "/v1/objects", query)[0]
forms = [
    ("no header", [], 401), ("empty", [("Authorization", "")], 401), ("Bearer alone", [("Authorization", "Bearer")], 401),
    ("Bearer and a space", [("Authorization", "Bearer ")], 401), ("lowercase bearer", [("Authorization", "bearer " + alice)], 401),
    ("Basic", [("Authorization", "Basic " + alice)], 401), ("the token bare", [("Authorization", alice)], 401),
    ("half the token", [("Authorization", "Bearer " + alice[:32])], 401), ("the token and a character", [("Authorization", "Bearer " + alice + "0")], 401),
    ("the token uppercase", [("Authorization", "Bearer " + alice.upper())], 401),
    ("the token's hash", [("Authorization", "Bearer " + __import__("hashlib").sha256(alice.encode()).hexdigest())], 401),
    ("two tokens in one header", [("Authorization", "Bearer " + alice + ", Bearer " + bob)], 401),
    ("two tokens, a space between", [("Authorization", "Bearer " + "0" * 64 + " " + alice)], 401),
]
for name, hs, want in forms:
    got = st(hs)
    check(f"J1 {name}: {want}", got == want, str(got))
note("J2 spaces around the token (trimmed)", st([("Authorization", "Bearer   " + alice + "  ")]))
note("J2 lowercase header name", st([("authorization", "Bearer " + alice)]))
qb = {"tenant": "root/pb", "kind": "workload"}
note("J3 two headers, alice then bob, reading root/pa and root/pb", (st([("Authorization", "Bearer " + alice), ("Authorization", "Bearer " + bob)]), st([("Authorization", "Bearer " + alice), ("Authorization", "Bearer " + bob)], qb)))
note("J3 two headers, a bad token then alice, reading root/pa", st([("Authorization", "Bearer " + "0" * 64), ("Authorization", "Bearer " + alice)]))
note("J3 two headers, alice then a bad token, reading root/pa", st([("Authorization", "Bearer " + alice), ("Authorization", "Bearer " + "0" * 64)]))
both = raw([("Authorization", "Bearer " + alice), ("Authorization", "Bearer " + bob)], "GET", "/v1/objects", qb)
check("J3 two headers never read with one token's name what the other may read: alice first, root/pb", both[0] == 404, str(both[:2]))

print("== K. a query that names two tenants, or a tenant and an identity")
for qs in ["tenant=root/pa&tenant=root/pb&kind=workload", "tenant=root/pb&tenant=root/pa&kind=workload", "tenant=root/pa&kind=workload&tenant=root/pb"]:
    r = raw([("Authorization", "Bearer " + alice)], "GET", "/v1/objects", qs)
    check(f"K1 {qs}: none of the sibling's rows", id_b.encode() not in r[1] and b"root/pb" not in r[1], str(r[:2])[:300])
for path in ["/v1/objects", "/v1/kinds", "/v1/changesets", "/v1/usage", "/v1/diff", "/v1/decisions", "/v1/secret/list"]:
    a = call(alice, "GET", path, {"id": id_b, "tenant": "root/pa", "kind": "workload", "from": "1.1"})
    b = call(alice, "GET", path, {"id": missing, "tenant": "root/pa", "kind": "workload", "from": "1.1"})
    same(f"K2 {path} with the sibling's identity and the own tenant: equals a missing identity", a, b)
for extra in [{"at": "1.999999"}, {"at": "nonsense"}, {"at": "1.0"}, {"at": "0"}, {"to": "1.3", "from": "1.9"}]:
    a = call(alice, "GET", "/v1/diff", dict({"tenant": "root/pb", "from": "1.1"}, **extra))
    b = call(alice, "GET", "/v1/diff", dict({"tenant": "root/pb-nosuch", "from": "1.1"}, **extra))
    same(f"K3 diff of the sibling with {extra}: equals a missing tenant", a, b)
    a = call(alice, "GET", "/v1/object", dict({"id": id_b}, **extra))
    b = call(alice, "GET", "/v1/object", dict({"id": missing}, **extra))
    same(f"K3 object by the sibling's identity with {extra}: equals a missing identity", a, b)
# Before a tenant existed: its path at an index before it was made, against a missing path.
a = call(alice, "GET", "/v1/objects", {"tenant": "root/pa", "kind": "workload", "at": "1.1"})
b = call(alice, "GET", "/v1/objects", {"tenant": "root/pa-nosuch", "kind": "workload", "at": "1.1"})
same("K4 the own tenant as of an index before it was made: equals a missing tenant", a, b)

print("== L. a tenant deleted and made again under a token's line")
setup(ROOT, "root", [put("tenant", "pc")])
carl = token("probe-carl", "admin", "root/pc")
wc = setup(carl, "root/pc", [put("workload", "old", image=IMG, memory=33554432)])
idx_old = wc["index"]
rm = apply(carl, "root/pc", [{"op": "delete", "kind": "workload", "name": "old"}])
dl = apply(ROOT, "root", [{"op": "delete", "kind": "tenant", "name": "pc"}])
note("L1 the root deletes tenant pc", (dl[0], dl[1][:200]))
if dl[0] == 200:
    r = call(carl, "GET", "/v1/objects", {"tenant": "root/pc", "kind": "workload"})
    r2 = call(carl, "GET", "/v1/objects", {"tenant": "root/pc-nosuch", "kind": "workload"})
    same("L2 the token of a deleted tenant reads it as a missing one", r, r2)
    r = call(carl, "GET", "/v1/object", {"tenant": "root/pc", "kind": "workload", "name": "old", "at": idx_old})
    note("L2 the token of a deleted tenant reads its past", (r[0], r[1][:120]))
    mk = apply(ROOT, "root", [put("tenant", "pc")])
    setup(ROOT, "root/pc", [put("workload", "new-owner", image=IMG, memory=33554432)])
    r = call(carl, "GET", "/v1/objects", {"tenant": "root/pc", "kind": "workload"})
    note("L3 the old token on a new tenant made at the same path", (r[0], [o["name"] for o in json.loads(r[1])] if r[0] == 200 else r[1][:120]))
    w = apply(carl, "root/pc", [put("workload", "by-old-token", image=IMG, memory=33554432)])
    note("L3 the old token writes in the new tenant", (w[0], w[1][:120]))
    r = call(carl, "GET", "/v1/object", {"tenant": "root/pc", "kind": "workload", "name": "old", "at": idx_old})
    note("L3 the old token reads the first tenant's past by the path", (r[0], r[1][:120]))
    r = call(carl, "GET", "/v1/object", {"id": wc["objects"][0]["id"], "at": idx_old})
    note("L3 the old token reads the first tenant's past by identity", (r[0], r[1][:120]))

print(f"attack: {len(failed)} failed" + (": " + "; ".join(failed) if failed else ""))
PY
rc=$?
if [ -s "$WORK/ngd.err" ]; then
	echo "ngd's errors:"
	tail -20 "$WORK/ngd.err"
fi
exit $rc
