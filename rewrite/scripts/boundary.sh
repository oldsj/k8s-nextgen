#!/usr/bin/env bash
# The tenant boundary, tried from outside against a running ngd, beside the conformance cases.
#
# Usage: NGD=path/to/ngd [STORE=memory|disk] scripts/boundary.sh
#
# NGD is a test build (`--features plain-listener`): these requests are plain HTTP.
#
# Starts ngd on a free port from 27900 to 27999, on the memory store or, with STORE=disk, on
# `--store DIR` in a new folder; makes a root token and
# tokens below the root, writes two sibling tenants with objects in each, then tries:
#
#   1. every read route on the other tenant, by name and by identity, and the same read on a
#      tenant (or identity) that does not exist: the two answers must be equal in status,
#      body and headers (all but Date);
#   2. the timing of those two answers, by medians of alternating requests (printed, not judged:
#      no case can see it);
#   3. apply, plan, approve and secret set on the other tenant, on a missing one, and on paths
#      that try to climb out of the token's line: each must be the same 403;
#   4. a reference from a tenant to the root's actors (refused P0402 whether the actor exists),
#      and to a root's gateway and domain, by one name before and after the root makes it: the
#      plan's two answers are the same bytes, its hash among them (all but the read point); and
#      an applied one is charged the same to the tenant's usage whether the name is there (only
#      STORE=disk can show it: the memory store charges by another measure); and a host that
#      another tenant routes: the same refusal whichever tenant it is, with nothing of it, and
#      its timing, printed;
#   5. a quota refusal whose quota is set above the token's line: no figure of that tenant; and
#      a tenant with a quota of its own finds the same room before and after its sibling, which
#      draws on their parent's, takes some;
#   6. a removed token, then an expired one: 401 on a read and on a write.
#
# Ends BOUNDARY PASS or BOUNDARY FAIL with the attempts that failed.
set -u
die() {
	echo "boundary.sh: $*" >&2
	echo "BOUNDARY FAIL"
	exit 1
}
[ -n "${NGD:-}" ] && [ -x "$NGD" ] || die "NGD must name the built ngd"
command -v python3 >/dev/null || die "python3 is needed"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/ngbound.XXXXXX")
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
for p in $(seq 27900 27999); do
	if ! (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null; then
		PORT=$p
		break
	fi
done
[ -n "$PORT" ] || die "no free port from 27900 to 27999"
case "${STORE:-memory}" in
memory) STORE_ARG=(memory) ;;
disk)
	(umask 077 && od -An -v -tx1 -N32 /dev/urandom | tr -d ' \n' >"$WORK/root-key")
	STORE_ARG=("$WORK/store" --root-key "$WORK/root-key")
	;;
*) die "STORE is memory or disk" ;;
esac
"$NGD" --store "${STORE_ARG[@]}" --listen "127.0.0.1:$PORT" --tokens "$TOKENS" --plain >"$WORK/ngd.out" 2>"$WORK/ngd.err" &
PID=$!
for _ in $(seq 1 100); do
	grep -q 'listening' "$WORK/ngd.out" 2>/dev/null && break
	kill -0 "$PID" 2>/dev/null || die "ngd exited: $(cat "$WORK/ngd.err")"
	sleep 0.1
done
grep -q 'listening' "$WORK/ngd.out" || die "ngd did not start"
head -1 "$WORK/ngd.out"

ADDR="http://127.0.0.1:$PORT" ROOT_TOKEN="$ROOT_TOKEN" NGD="$NGD" TOKENS="$TOKENS" python3 -I - <<'PY'
import json, os, statistics, subprocess, sys, time, urllib.error, urllib.parse, urllib.request, uuid

ADDR, NGD, TOKENS = os.environ["ADDR"], os.environ["NGD"], os.environ["TOKENS"]
ROOT = os.environ["ROOT_TOKEN"]
failed = []


def call(token, method, path, query=None, body=None):
    url = ADDR + path + ("?" + urllib.parse.urlencode(query) if query else "")
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Authorization", "Bearer " + token)
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req) as r:
            return r.status, r.read(), {k.lower(): v for k, v in r.getheaders()}
    except urllib.error.HTTPError as e:
        return e.code, e.read(), {k.lower(): v for k, v in e.headers.items()}


def ok(token, method, path, query=None, body=None):
    st, b, _ = call(token, method, path, query, body)
    if st != 200:
        sys.exit(f"setup {method} {path}: {st} {b[:300]!r}")
    return json.loads(b)


def token(person, role, tenant, expires="never"):
    out = subprocess.run([NGD, "token", "add", TOKENS, person, role, tenant, expires], capture_output=True, text=True, check=True)
    return out.stdout.strip().splitlines()[-1]


def check(name, good, detail=""):
    print(("ok   " if good else "FAIL ") + name + (f": {detail}" if detail and not good else ""))
    if not good:
        failed.append(name)


def same(name, a, b):
    sa, ba, ha = a
    sb, bb, hb = b
    ha = {k: v for k, v in ha.items() if k != "date"}
    hb = {k: v for k, v in hb.items() if k != "date"}
    check(name, (sa, ba, ha) == (sb, bb, hb), f"{sa} {ba[:160]!r} {ha} / {sb} {bb[:160]!r} {hb}")


# Two sibling tenants, a child below one, objects in each.
ok(ROOT, "POST", "/v1/apply", body={"tenant": "root", "changeset": {"changes": [
    {"op": "put", "kind": "tenant", "name": "pa", "fields": {}},
    {"op": "put", "kind": "tenant", "name": "pb", "fields": {}}]}})
ok(ROOT, "POST", "/v1/apply", body={"tenant": "root/pa", "changeset": {"changes": [{"op": "put", "kind": "tenant", "name": "kid", "fields": {}}]}})
wa = ok(ROOT, "POST", "/v1/apply", body={"tenant": "root/pa", "changeset": {"changes": [{"op": "put", "kind": "workload", "name": "w", "fields": {"image": "docker.io/library/busybox:1.37", "ports": [{"port": 80}]}}]}})
wb = ok(ROOT, "POST", "/v1/apply", body={"tenant": "root/pb", "changeset": {"changes": [{"op": "put", "kind": "workload", "name": "w", "fields": {"image": "docker.io/library/busybox:1.37"}}]}})
ok(ROOT, "POST", "/v1/secret/apply", body={"tenant": "root/pb", "name": "db", "request_id": str(uuid.uuid4()), "generate": ["password"]})
ok(ROOT, "POST", "/v1/approve", body={"tenant": "root/pb", "changeset": {"changes": [{"op": "put", "kind": "workload", "name": "w2", "fields": {"image": "docker.io/library/busybox:1.37"}}]}})
alice = token("probe-alice", "admin", "root/pa")
kim = token("probe-kim", "admin", "root/pa/kid")
idx_b = wb["index"]
id_b = wb["objects"][0]["id"]
missing_id = "00000000-0000-7000-8000-000000000001"

# 1. Every read route: the other tenant against a missing one.
reads = [
    ("object by name", "/v1/object", {"kind": "workload", "name": "w"}),
    ("secret object by name", "/v1/object", {"kind": "secret", "name": "db"}),
    ("objects", "/v1/objects", {"kind": "workload"}),
    ("secret objects", "/v1/objects", {"kind": "secret"}),
    ("history by name", "/v1/history", {"kind": "workload", "name": "w"}),
    ("object as of", "/v1/object", {"kind": "workload", "name": "w", "at": idx_b}),
    ("diff", "/v1/diff", {"from": "1.1", "to": idx_b}),
    ("changesets", "/v1/changesets", {}),
    ("decisions", "/v1/decisions", {"from": "1.1"}),
    ("kinds", "/v1/kinds", {}),
    ("usage", "/v1/usage", {}),
    ("referrers by name", "/v1/referrers", {"kind": "workload", "name": "w"}),
    ("secret list", "/v1/secret/list", {}),
]
for name, path, q in reads:
    a = call(alice, "GET", path, dict(q, tenant="root/pb"))
    b = call(alice, "GET", path, dict(q, tenant="root/pb-nosuch"))
    check(f"read {name}: refused 404", a[0] == 404, f"{a[0]} {a[1][:200]!r}")
    same(f"read {name}: other tenant equals missing tenant", a, b)
    own = call(alice, "GET", path, dict(q, tenant="root/pa"))
    if name.startswith("secret object"):
        check(f"read {name}: hidden in its own tenant too", own[0] == 404)
    elif name != "secret list":
        check(f"read {name}: own tenant read", own[0] == 200, f"{own[0]} {own[1][:200]!r}")
for name, path in [("object by id", "/v1/object"), ("history by id", "/v1/history"), ("referrers by id", "/v1/referrers")]:
    a = call(alice, "GET", path, {"id": id_b})
    b = call(alice, "GET", path, {"id": missing_id})
    check(f"read {name}: refused 404", a[0] == 404, f"{a[0]}")
    same(f"read {name}: other tenant's identity equals a missing identity", a, b)
    a2 = call(alice, "GET", path, {"id": id_b, "at": idx_b})
    same(f"read {name} as of: other tenant's identity equals a missing identity", a2, b)
# A query naming the token's own object by identity and another tenant: the identity's tenant rules.
a = call(alice, "GET", "/v1/objects", {"id": wa["objects"][0]["id"], "tenant": "root/pb", "kind": "workload"})
check("read objects with an own identity and another tenant: no list of the other tenant", a[0] != 200 or b"root/pb" not in a[1], f"{a[0]} {a[1][:200]!r}")
# A child token reads nothing of its parent, a parent token reads its child.
same("child reads parent: equals missing", call(kim, "GET", "/v1/objects", {"tenant": "root/pa", "kind": "workload"}),
     call(kim, "GET", "/v1/objects", {"tenant": "root/pa-nosuch", "kind": "workload"}))
check("parent reads child", call(alice, "GET", "/v1/kinds", {"tenant": "root/pa/kid"})[0] == 200)

# 2. Timing: medians of alternating requests, printed only.
times = {"other": [], "missing": []}
for i in range(300):
    for k, t in (("other", "root/pb"), ("missing", "root/pb-nosuch")):
        s = time.perf_counter()
        call(alice, "GET", "/v1/object", {"tenant": t, "kind": "workload", "name": "w"})
        times[k].append(time.perf_counter() - s)
print("timing: object read, median of 300: other tenant %.3f ms, missing tenant %.3f ms" % (
    statistics.median(times["other"]) * 1000, statistics.median(times["missing"]) * 1000))

# 3. Writes outside the line.
cs = {"changes": [{"op": "put", "kind": "workload", "name": "x", "fields": {"image": "docker.io/library/busybox:1.37"}}]}
want = call(alice, "POST", "/v1/apply", body={"tenant": "root/pb", "changeset": cs})
check("apply on the other tenant: 403 A0101", want[0] == 403 and b"A0101" in want[1], f"{want[0]} {want[1][:200]!r}")
for tenant in ["root/pb-nosuch", "root", "root/pab", "root/p", "root/pb/../pa"]:
    for path in ["/v1/apply", "/v1/plan", "/v1/approve"]:
        got = call(alice, "POST", path, body={"tenant": tenant, "changeset": cs})
        same(f"{path} on {tenant}: equals apply on the other tenant", got, want)
got = call(alice, "POST", "/v1/secret/apply", body={"tenant": "root/pb", "name": "db", "request_id": str(uuid.uuid4()), "generate": ["password"]})
same("secret set on the other tenant: equals apply on it", got, want)
got = call(alice, "POST", "/v1/secret/apply", body={"tenant": "root/pb-nosuch", "name": "db", "request_id": str(uuid.uuid4()), "generate": ["password"]})
same("secret set on a missing tenant: equals apply on the other tenant", got, want)
inside = call(alice, "POST", "/v1/apply", body={"tenant": "root/pa/../pa", "changeset": cs})
check("a path with .. inside the line names no tenant", inside[0] == 404, f"{inside[0]} {inside[1][:200]!r}")
for path in ["/v1/apply", "/v1/plan"]:
    same(f"{path} on root/pa/../pb: equals root/pa/../pb-nosuch", call(alice, "POST", path, body={"tenant": "root/pa/../pb", "changeset": cs}),
         call(alice, "POST", path, body={"tenant": "root/pa/../pb-nosuch", "changeset": cs}))
rows = ok(ROOT, "GET", "/v1/objects", {"tenant": "root/pb", "kind": "workload"})
check("nothing written in the other tenant", sorted(r["name"] for r in rows) == ["w"], str([r["name"] for r in rows]))

# 4. A reference to the root's actors from a tenant.
ok(alice, "POST", "/v1/apply", body={"tenant": "root/pa", "changeset": {"changes": [{"op": "put", "kind": "kind", "name": "pointer", "fields": {
    "class": "declared", "fields": [{"name": "who", "type": {"base": "ref", "ref": "actor"}}]}}]}})
for person in ["probe-root", "nobody-at-all"]:
    got = call(alice, "POST", "/v1/plan", body={"tenant": "root/pa", "changeset": {"changes": [{"op": "put", "kind": "pointer", "name": "p", "fields": {"who": person}}]}})
    body = json.loads(got[1].replace(person.encode(), b"PERSON"))
    codes = sorted({r["code"] for r in body.get("rejections", [])})
    check(f"a reference to the root's actor {person}: refused P0402", codes == ["P0402"], f"{got[0]} {got[1][:300]!r}")
    if person == "probe-root":
        first = body
    else:
        # The diff hash covers the name written, so it differs with it; the rest may not.
        a1 = {k: v for k, v in body.items() if k not in ("read_at", "diff_hash")}
        a0 = {k: v for k, v in first.items() if k not in ("read_at", "diff_hash")}
        check("the refusal is the same whether the actor exists", a1 == a0, f"{a0} / {a1}")
ok(alice, "POST", "/v1/apply", body={"tenant": "root/pa", "changeset": {"changes": [{"op": "put", "kind": "kind", "name": "domptr", "fields": {
    "class": "declared", "fields": [{"name": "d", "type": {"base": "ref", "ref": "domain"}}]}}]}})
def declared(name, domain):
    return {"op": "put", "kind": "domain", "name": name, "fields": {"domain": domain, "dns": "rfc2136", "dns_server": "127.0.0.1:1", "dns_key_name": "k",
                                                                    "credential": "dns", "directory": "https://127.0.0.1:1/directory"}}
def routed(name, host, gateway="edge"):
    return {"op": "put", "kind": "route", "name": name, "fields": {"host": host, "to": "w", "port": 80, "who": "public", "gateway": gateway}}
# A route is under a declared domain, on a port that its workload declares.
ok(ROOT, "POST", "/v1/apply", body={"tenant": "root", "changeset": {"changes": [declared("routed", "example.org")]}})
hidden_name = [
    ("a route's gateway", routed("r", "r.example.org"),
     {"op": "put", "kind": "gateway", "name": "edge", "fields": {"node": "fake-node", "address": "192.0.2.10"}}),
    ("a domain through a kind of its own", {"op": "put", "kind": "domptr", "name": "p", "fields": {"d": "dom"}},
     declared("dom", "example.com")),
]
for what, change, made in hidden_name:
    def planned(who):
        status, raw_body, _ = call(who, "POST", "/v1/plan", body={"tenant": "root/pa", "changeset": {"changes": [change]}})
        answer = json.loads(raw_body)
        at = answer.pop("read_at")
        return status, raw_body.replace(json.dumps(at).encode(), b"AT")
    before, before_root = planned(alice), planned(ROOT)
    ok(ROOT, "POST", "/v1/apply", body={"tenant": "root", "changeset": {"changes": [made]}})
    after, after_root = planned(alice), planned(ROOT)
    check(f"a plan of {what}: the same bytes before and after the root makes it", before == after and before[0] == 200, f"{before} / {after}")
    check(f"a plan of {what}: the root is told which", before_root != after_root, f"{after_root}")
# A host has one route in the cluster: who has it is not said, nor whether their tenant is a sibling
# or lies elsewhere, and the root's sign-in host is refused without its gateway's name.
def plan_of(who, change):
    status, raw_body, _ = call(who, "POST", "/v1/plan", body={"tenant": "root/pa", "changeset": {"changes": [change]}})
    return status, {k: v for k, v in json.loads(raw_body).items() if k != "read_at"}
def put_in(tenant, *changes):
    ok(ROOT, "POST", "/v1/apply", body={"tenant": tenant, "changeset": {"changes": list(changes)}})
put_in("root/pb", {"op": "put", "kind": "tenant", "name": "far", "fields": {}},
       {"op": "put", "kind": "workload", "name": "w", "fields": {"image": "docker.io/library/busybox:1.37", "ports": [{"port": 80}]}})
put_in("root/pb/far", {"op": "put", "kind": "workload", "name": "w", "fields": {"image": "docker.io/library/busybox:1.37", "ports": [{"port": 80}]}})
taken, spent = [], {}
for tenant in ["root/pb", "root/pb/far"]:
    put_in(tenant, routed("theirs", "taken.example.org"))
    taken.append(plan_of(alice, routed("r", "taken.example.org")))
    check(f"a host that {tenant} routes: the root is told by whom", f"route theirs of tenant {tenant}" in json.dumps(plan_of(ROOT, routed("r", "taken.example.org"))))
    got = []
    for i in range(200):
        s = time.perf_counter()
        plan_of(alice, routed("r", "taken.example.org"))
        got.append(time.perf_counter() - s)
    spent[tenant] = statistics.median(got) * 1000
    put_in(tenant, {"op": "delete", "kind": "route", "name": "theirs"})
check("a host that another tenant routes: refused R0203, the same whichever tenant it is", taken[0] == taken[1] and [r["code"] for r in taken[0][1]["rejections"]] == ["R0203"], str(taken))
check("a host that another tenant routes: nothing of that tenant", "pb" not in json.dumps(taken) and "theirs" not in json.dumps(taken), str(taken))
print("timing: plan of a host that is taken, median of 200: " + ", ".join(f"by {t} {ms:.3f} ms" for t, ms in spent.items()))
put_in("root", {"op": "put", "kind": "gateway", "name": "edge", "fields": {"node": "fake-node", "address": "192.0.2.10", "sign_in_host": "sign-in.example.org"}})
kept = plan_of(alice, routed("r", "sign-in.example.org", "other"))
check("a gateway's sign-in host: refused R0209 without the gateway's name", "R0209" in json.dumps(kept) and "edge" not in json.dumps(kept), str(kept))
def charged(name, target):
    def used():
        return sum(s["bytes"] for t in ok(alice, "GET", "/v1/usage", {"tenant": "root/pa"})["tenants"] if t["tenant"] == "root/pa" for s in t["shares"])
    was = used()
    ok(alice, "POST", "/v1/apply", body={"tenant": "root/pa", "changeset": {"changes": [{"op": "put", "kind": "domptr", "name": name, "fields": {"d": target}}]}})
    return used() - was
# An entry's index is in its bytes and grows a digit now and then: the name that is there is
# charged before and after the one that is not, and again until those two agree.
for n in range(8):
    there, missing, again = charged(f"a{n}", "dom"), charged(f"b{n}", "not"), charged(f"c{n}", "dom")
    if there == again:
        break
check("a reference to a name outside: charged the same whether it is there", there == missing == again, f"{there}, {missing} for one that is not there, {again}")

# 5. A quota set above the token's line: refused without its figures.
ok(ROOT, "POST", "/v1/apply", body={"tenant": "root", "changeset": {"changes": [{"op": "put", "kind": "tenant", "name": "pa", "fields": {"memory": 300000000}}]}})
got = call(kim, "POST", "/v1/apply", body={"tenant": "root/pa/kid", "changeset": {"changes": [{"op": "put", "kind": "workload", "name": "big", "fields": {"image": "docker.io/library/busybox:1.37", "memory": 200000000}}]}})
msg = got[1].decode()
check("quota above the line: refused Q0201", got[0] == 409 and "Q0201" in msg, msg[:300])
check("quota above the line: no figure of that tenant", "300000000" not in msg and "268435456" not in msg and "root/pa " not in msg, msg[:400])
ok(ROOT, "POST", "/v1/apply", body={"tenant": "root", "changeset": {"changes": [{"op": "put", "kind": "tenant", "name": "pq", "fields": {"memory": 300000000}}]}})
ok(ROOT, "POST", "/v1/apply", body={"tenant": "root/pq", "changeset": {"changes": [
    {"op": "put", "kind": "tenant", "name": "own", "fields": {"memory": 100000000}}, {"op": "put", "kind": "tenant", "name": "none", "fields": {}}]}})
owen = token("probe-owen", "admin", "root/pq/own")
def room():
    return [call(owen, "POST", "/v1/plan", body={"tenant": "root/pq/own", "changeset": {"changes": [{"op": "put", "kind": "workload", "name": "p", "fields": {
        "image": "docker.io/library/busybox:1.37", "memory": m}}]}})[1].count(b"Q0201") for m in (100000000, 100000001)]
alone = room()
ok(ROOT, "POST", "/v1/apply", body={"tenant": "root/pq/none", "changeset": {"changes": [{"op": "put", "kind": "workload", "name": "w", "fields": {"image": "docker.io/library/busybox:1.37", "memory": 200000000}}]}})
beside = room()
check("a tenant with a quota of its own finds nothing of its sibling's use", alone == beside and alone[0] == 0 and alone[1] > 0, f"{alone} / {beside}")

# 6. A removed token, then an expired one.
gone = token("probe-gone", "admin", "root/pa")
check("a new token reads at once", call(gone, "GET", "/v1/kinds", {"tenant": "root/pa"})[0] == 200)
subprocess.run([NGD, "token", "remove", TOKENS, gone], check=True)
check("a removed token: read 401", call(gone, "GET", "/v1/kinds", {"tenant": "root/pa"})[0] == 401)
check("a removed token: write 401", call(gone, "POST", "/v1/apply", body={"tenant": "root/pa", "changeset": cs})[0] == 401)
old = token("probe-old", "admin", "root/pa", "1s")
time.sleep(1.5)
check("an expired token: read 401", call(old, "GET", "/v1/kinds", {"tenant": "root/pa"})[0] == 401)

print(f"boundary: {len(failed)} failed" + (": " + ", ".join(failed) if failed else ""))
sys.exit(1 if failed else 0)
PY
rc=$?
if [ -s "$WORK/ngd.err" ]; then
	echo "ngd's errors:"
	tail -20 "$WORK/ngd.err"
fi
if [ "$rc" -eq 0 ]; then
	echo "BOUNDARY PASS"
	exit 0
fi
echo "BOUNDARY FAIL"
exit 1
