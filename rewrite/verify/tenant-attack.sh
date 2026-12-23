#!/usr/bin/env bash
# An independent reviewer's attacks on the tenant boundary (PLAN.md section 2, T4), beyond
# scripts/boundary.sh and verify/boundary-attack.sh, and what the fix of its findings added.
#
# Usage: NGD=path/to/ngd verify/tenant-attack.sh   (a test build: --features plain-listener)
#
# Starts ngd on a free port from 27500 to 27599 and tries, each printed as "ok", "FAIL" (the
# claim broke) or "note" (printed for the report, not judged). It ends with a count of FAILs.
#
#   P. one tenant's admin nests tenants below its own line, then a memory quota check walks what
#      is below. With no limit on the depth and a walk that recursed, ngd aborted for everyone:
#      a tenant deeper than 64 is refused (P0208), and the walk of the deepest tree answers.
#   Q. a tenant applies a reference to a root object it may not see, once to one that exists and
#      once to one that does not: its own /v1/usage, the object and its history say the same.
#      The entry's bytes once held the identity the name resolved to.
#   R. held negatives: a sibling's object by identity equals a missing identity; a token cannot
#      write an actor or a grant (P0402).
#   S. one request of at most 8 MiB that would come to gigabytes: sub-fields filled in every
#      record of a list, a default in every object, a refusal that repeats a kind's values, a
#      reference for every four bytes. ngd runs with 3 GiB of address space and must answer.
#   T. what one tenant's requests cost the others: 90,000 references that wait for one root name
#      do not stop the root from making that object, nor hold the turn when it does; one more that
#      waits does not make the root's approval stale. How long the rest held the turn is printed.
set -u
die() {
	echo "tenant-attack.sh: $*" >&2
	exit 1
}
[ -n "${NGD:-}" ] && [ -x "$NGD" ] || die "NGD must name the built ngd"
command -v python3 >/dev/null || die "python3 is needed"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/ngtenant.XXXXXX")
PID=""
start() {
	# start ngd on $1 (memory or a folder); sets PORT and PID.
	PORT=""
	for p in $(seq 27500 27599); do
		if ! (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null; then PORT=$p; break; fi
	done
	[ -n "$PORT" ] || die "no free port from 27500 to 27599"
	# The limit makes a request that grows without bound end ngd here, not the machine.
	(
		ulimit -v 3145728
		export MALLOC_ARENA_MAX=2
		exec "$NGD" --plain --root-key "$WORK/root-key" --store "$1" --listen "127.0.0.1:$PORT" --tokens "$TOKENS"
	) >"$WORK/ngd.out" 2>"$WORK/ngd.err" &
	PID=$!
	for _ in $(seq 1 200); do
		grep -q listening "$WORK/ngd.out" 2>/dev/null && return
		kill -0 "$PID" 2>/dev/null || die "ngd exited: $(cat "$WORK/ngd.err")"
		sleep 0.1
	done
	die "ngd did not start"
}
stop() {
	[ -n "$PID" ] && { kill "$PID" 2>/dev/null; wait "$PID" 2>/dev/null; }
	PID=""
}
cleanup() { stop; rm -rf "$WORK"; }
trap cleanup EXIT
trap 'exit 130' INT TERM
TOKENS=$WORK/tokens
(umask 077 && od -An -v -tx1 -N32 /dev/urandom | tr -d ' \n' >"$WORK/root-key")
: >"$TOKENS"
chmod 600 "$TOKENS"
ROOT_TOKEN=$("$NGD" token add "$TOKENS" probe-root admin root never | tail -1) || die "ngd token add"

# How deep to nest for P. A tokio worker has a 2 MiB stack; the recursion overflows well below
# this. Fewer than the depth needed would pass a crash that a real attacker still reaches.
DEPTH=${DEPTH:-4000}

run() {
	PORT="$PORT" ROOT_TOKEN="$ROOT_TOKEN" NGD="$NGD" TOKENS="$TOKENS" DEPTH="$DEPTH" PHASE="$1" python3 -I - <<'PY'
import http.client, json, os, subprocess, sys, time, urllib.parse
PORT, NGD, TOKENS = int(os.environ["PORT"]), os.environ["NGD"], os.environ["TOKENS"]
ROOT, DEPTH, PHASE = os.environ["ROOT_TOKEN"], int(os.environ["DEPTH"]), os.environ["PHASE"]
IMG, MEM = "docker.io/library/busybox:1.37", 33554432
failed = []
def call(tok, method, path, query=None, body=None, timeout=300):
    url = path + ("?" + urllib.parse.urlencode(query) if query else "")
    data = None if body is None else json.dumps(body).encode()
    c = http.client.HTTPConnection("127.0.0.1", PORT, timeout=timeout)
    h = {"Authorization": "Bearer " + tok}
    if data is not None: h["Content-Type"] = "application/json"
    try:
        c.request(method, url, data, h); r = c.getresponse()
        return r.status, r.read()
    except Exception as e:
        return 0, repr(e).encode()
    finally: c.close()
def J(r): return json.loads(r[1])
def apply(tok, tenant, changes): return call(tok, "POST", "/v1/apply", body={"tenant": tenant, "changeset": {"changes": changes}})
def plan(tok, tenant, changes): return call(tok, "POST", "/v1/plan", body={"tenant": tenant, "changeset": {"changes": changes}})
def put(kind, name, **f): return {"op": "put", "kind": kind, "name": name, "fields": f}
def tok(person, role, tenant):
    return subprocess.run([NGD, "token", "add", TOKENS, person, role, tenant, "never"], capture_output=True, text=True, check=True).stdout.strip().splitlines()[-1]
def setup(t, tenant, changes):
    r = apply(t, tenant, changes)
    if r[0] != 200: sys.exit(f"setup {tenant}: {r[0]} {r[1][:300]!r}")
    return J(r)
def check(name, good, detail=""):
    print(("ok   " if good else "FAIL ") + name + (f": {detail}" if detail and not good else ""))
    if not good: failed.append(name)
def note(name, detail): print("note " + name + ": " + str(detail))

def alive():
    return call(ROOT, "GET", "/v1/kinds", {"tenant": "root"}, timeout=30)[0] == 200

if PHASE == "dos":
    # The attacker is an admin on its own line. It sets a memory quota inside its own subtree,
    # then nests tenants with no quota of their own below it. A later memory check in the
    # quota'd ancestor walks the whole subtree.
    setup(ROOT, "root", [put("tenant", "atk", memory=100000000)])
    q = tok("probe-atk", "admin", "root/atk")
    path, built, last = "root/atk", 1, None
    while built < DEPTH:
        last = apply(q, path, [put("tenant", "t")])
        if last[0] != 200: break
        path, built = path + "/t", built + 1
    check("P a tenant 65 deep is refused P0208, and one 64 deep is not", built == 64 and last[0] == 409 and b"P0208" in last[1],
          f"{built} deep, then {last[0]} {last[1][:160]!r}")
    r = apply(q, "root/atk", [put("workload", "w", image=IMG, memory=MEM)])
    note("P workload put in the quota'd ancestor", f"{r[0]} {r[1][:80]!r}")
    check("P one tenant's nesting does not crash ngd for the cluster", alive(), "ngd is gone")

if PHASE == "leak":
    dom = dict(domain="example.com", dns="rfc2136", dns_server="127.0.0.1:1", dns_key_name="k",
               credential="dns", directory="https://127.0.0.1:1/directory")
    # Names of one length: a name's own bytes are charged, and are the writer's.
    THERE, NOT = "secret-root-name", "absent-root-name"
    setup(ROOT, "root", [put("tenant", "pa"), put("domain", THERE, **dom)])
    alice = tok("probe-alice", "admin", "root/pa")
    setup(alice, "root/pa", [put("kind", "ptr", **{"class": "declared",
          "fields": [{"name": "d", "type": {"base": "ref", "ref": "domain"}}]})])
    def ubytes():
        s = [x for x in J(call(alice, "GET", "/v1/usage", {"tenant": "root/pa"}))["tenants"] if x["tenant"] == "root/pa"][0]["shares"]
        return s[0]["bytes"] if s else 0
    def charged(name, target):
        b = ubytes(); setup(alice, "root/pa", [put("ptr", name, d=target)]); return ubytes() - b
    def seen(name, path="/v1/object"):
        o = J(call(alice, "GET", path, {"tenant": "root/pa", "kind": "ptr", "name": name}))
        return [[{k: v for k, v in x.items() if k != "name"} for x in r["refs"]] for r in (o if type(o) is list else [o])]
    # An entry's index and running time are in its bytes and grow a digit now and then: the same
    # target is charged before and after the other, and again until those two agree.
    for n in range(8):
        there, absent, again = (charged(f"{c}{n}", t) for c, t in (("a", THERE), ("b", NOT), ("c", THERE)))
        if there == again: break
    note("Q usage bytes charged", f"exists={there}  missing={absent}  exists={again}")
    check("Q a tenant's own usage bytes do not reveal a withheld root object's existence", there == again == absent,
          f"{there} vs {absent}: the resolved identity is in the charge")
    for path in ("/v1/object", "/v1/history"):
        check(f"Q {path} withholds the identity either way", seen(f"a{n}", path) == seen(f"b{n}", path))
    # The missing one is made: nothing of the tenant's own moves.
    was = (ubytes(), seen(f"b{n}"), seen(f"b{n}", "/v1/history"), call(alice, "GET", "/v1/changesets", {"tenant": "root/pa"})[1])
    made = setup(ROOT, "root", [put("domain", NOT, **dom)])
    now = (ubytes(), seen(f"b{n}"), seen(f"b{n}", "/v1/history"), call(alice, "GET", "/v1/changesets", {"tenant": "root/pa"})[1])
    check("Q nothing of the tenant's own moves when the root makes the missing one", was == now, f"{was} / {now}")
    d = J(call(alice, "GET", "/v1/diff", {"tenant": "root/pa", "from": "1." + str(int(made["index"][2:]) - 1)}))
    check("Q nor does its diff over that entry", d["objects"] == [], d["objects"])

if PHASE == "held":
    setup(ROOT, "root", [put("tenant", "pa"), put("tenant", "pb")])
    alice, bob = tok("probe-alice", "admin", "root/pa"), tok("probe-bob", "admin", "root/pb")
    idb = setup(bob, "root/pb", [put("workload", "w", image=IMG, memory=MEM)])["objects"][0]["id"]
    a = call(alice, "GET", "/v1/object", {"id": idb, "tenant": "root/pa", "kind": "workload"})
    b = call(alice, "GET", "/v1/object", {"id": "00000000-0000-7000-8000-000000000001"})
    check("R a sibling's object by identity equals a missing identity", (a[0], a[1][:40]) == (b[0], b[1][:40]), f"{a[0]} / {b[0]}")
    r = apply(alice, "root/pa", [put("grant", "g", actor="x", tenant="y", role="admin")])
    check("R a token cannot write a grant (P0402)", r[0] == 409 and b"P0402" in r[1], f"{r[0]} {r[1][:120]!r}")
    r = apply(alice, "root/pa", [put("actor", "a", display="x", type="person")])
    check("R a token cannot write an actor (P0402)", r[0] == 409 and b"P0402" in r[1], f"{r[0]} {r[1][:120]!r}")

def body_size(tenant, changes): return len(json.dumps({"tenant": tenant, "changeset": {"changes": changes}}))
def under(name, r, took):
    note(f"{name}", f"{r[0]} in {took:.1f} s: {r[1][:150]!r}")
    check(f"{name}: ngd answers and is there after", r[0] in (200, 409, 413) and alive(), f"{r[0]} {r[1][:100]!r}")
def timed(f):
    s = time.time(); r = f(); return r, time.time() - s
def kind(name, *fields): return put("kind", name, **{"class": "declared", "fields": list(fields)})

if PHASE.startswith("grow"):
    setup(ROOT, "root", [put("tenant", "atk")])
    q = tok("probe-atk", "admin", "root/atk")
    which = PHASE.split("-")[1]
    MB = 1 << 20
    if which == "records":
        subs = [{"name": f"s{i}", "type": {"base": "int"}} for i in range(400)]
        setup(q, "root/atk", [kind("k", {"name": "l", "type": {"base": "list", "elem": {"base": "record", "fields": subs}}})])
        under("S sub-fields filled in every record of a list", *timed(lambda: apply(q, "root/atk", [put("k", "o", l=[{}] * (7 * MB // 4))])))
    if which == "fields":
        # Each list alone is filled with just less than 8 MiB; forty of them are not.
        subs = [{"name": f"s{i}", "type": {"base": "int"}} for i in range(20)]
        lists = [f"l{i}" for i in range(40)]
        ty = {"base": "list", "elem": {"base": "record", "fields": subs}}
        setup(q, "root/atk", [kind("k", *({"name": l, "type": ty} for l in lists))])
        many = [{}] * 50000
        under("S many fields, each with its records filled", *timed(lambda: apply(q, "root/atk", [put("k", "o", **{l: many for l in lists})])))
        if alive():
            under("S many defaults of one kind, each with its records filled",
                  *timed(lambda: apply(q, "root/atk", [kind("d", *({"name": l, "type": ty, "default": many} for l in lists))])))
    if which == "defaults":
        setup(q, "root/atk", [kind("k", {"name": "t", "type": {"base": "string"}, "default": "x" * MB})])
        under("S a default in every object", *timed(lambda: apply(q, "root/atk", [put("k", f"o{i}") for i in range(1000)])))
    if which == "refusals":
        setup(q, "root/atk", [kind("k", {"name": "e", "type": {"base": "enum", "values": ["x" * MB, "y"]}})])
        under("S a refusal that repeats the kind's values", *timed(lambda: apply(q, "root/atk", [put("k", f"o{i}", e="z") for i in range(1000)])))
    if which == "references":
        setup(q, "root/atk", [kind("k", {"name": "r", "type": {"base": "list", "elem": {"base": "ref", "ref": "k"}}})])
        under("S a reference for every four bytes", *timed(lambda: apply(q, "root/atk", [put("k", "o", r=["a"] * (6 * MB // 5))])))
    if which == "nesting":
        ty, v = {"base": "string"}, "x"
        for _ in range(60): ty, v = {"base": "list", "elem": ty}, [v]
        r = apply(q, "root/atk", [kind("k", {"name": "n", "type": ty})])
        if r[0] == 200:
            r = apply(q, "root/atk", [put("k", "o", n=v)])
            o = J(call(q, "GET", "/v1/object", {"tenant": "root/atk", "kind": "k", "name": "o"}))
            check("S what a kind takes is read back", o["fields"][0]["value"] == v, f"written with {r[0]}, read as {o['fields'][0]['value']!r}")
        else:
            check("S a type nested too deep to read back is refused", r[0] == 409 and b"P0104" in r[1], f"{r[0]} {r[1][:150]!r}")

if PHASE == "cost":
    setup(ROOT, "root", [put("tenant", "atk")])
    q = tok("probe-atk", "admin", "root/atk")
    n = 60000
    r, t = timed(lambda: apply(q, "root/atk", [kind("wide", *({"name": f"f{i}", "type": {"base": "int"}} for i in range(n)))]))
    note(f"T a kind of {n} fields", f"{r[0]} in {t:.1f} s: {r[1][:120]!r}")
    dom = dict(domain="example.com", dns="rfc2136", dns_server="127.0.0.1:1", dns_key_name="k", credential="dns", directory="https://127.0.0.1:1/directory")
    setup(q, "root/atk", [kind("ptr", {"name": "d", "type": {"base": "list", "elem": {"base": "ref", "ref": "domain"}}})])
    ap = J(call(ROOT, "POST", "/v1/approve", body={"tenant": "root", "changeset": {"changes": [put("domain", "early", **dom)]}}))["approval"]
    setup(q, "root/atk", [put("ptr", "one", d=["early"])])
    r = call(ROOT, "POST", "/v1/apply", body={"tenant": "root", "approval": ap})
    check("T a tenant's waiting reference does not make the root's approval stale", r[0] == 200, f"{r[0]} {r[1][:160]!r}")
    made = 0
    for i in range(9):
        r, t = timed(lambda: apply(q, "root/atk", [put("ptr", f"p{i}", d=["wanted"] * 10000)]))
        if r[0] == 200: made += 10000
    note("T references to one root name that is not there", f"{made} made, the last {r[0]} in {t:.1f} s: {r[1][:120]!r}")
    r, t = timed(lambda: apply(ROOT, "root", [put("domain", "wanted", **dom)]))
    check("T the root makes the object that 90,000 references wait for", made == 90000 and r[0] == 200 and t < 1,
          f"{made} waited; {r[0]} in {t:.2f} s: {r[1][:160]!r}")
    note("T making it took", f"{t * 1000:.0f} ms")
    if r[0] == 200:
        ref = lambda who: J(call(who, "GET", "/v1/object", {"tenant": "root/atk", "kind": "ptr", "name": "p8"}))["refs"][9999]
        check("T they resolved: the root reads the last one's target", ref(ROOT).get("target") == J(r)["objects"][0]["id"], ref(ROOT))
        check("T the tenant's own read withholds it still", ref(q).get("withheld") is True and "target" not in ref(q), ref(q))
        r, t = timed(lambda: apply(ROOT, "root", [{"op": "delete", "kind": "domain", "name": "wanted"}]))
        check("T its delete is refused P0301 for the first thousand", r[0] == 409 and b"P0301" in r[1] and t < 2, f"{r[0]} in {t:.2f} s: {r[1][:160]!r}")
        note("T refusing its delete took", f"{t * 1000:.0f} ms")
    check("T ngd is there after", alive())

print(f"__FAILED__ {len(failed)} " + ";".join(failed))
PY
}

total=0
phase() {
	out=$(run "$1")
	echo "$out"
	n=$(echo "$out" | sed -n 's/^__FAILED__ \([0-9]*\).*/\1/p')
	total=$((total + ${n:-1}))
}
echo "== P. tenants nested as deep as they go (memory store) =="
start memory
phase dos
# The run may have ended ngd; each phase that may starts another.
stop
echo "== Q. a withheld object's existence by what a tenant is charged (disk store) =="
start "$WORK/store"
phase leak
echo "== R. held negatives (same ngd) =="
phase held
stop
echo "== S. one request that would come to gigabytes (memory store) =="
for g in records fields defaults refusals references nesting; do
	start memory
	phase "grow-$g"
	stop
done
echo "== T. what one tenant's requests cost the others (disk store) =="
start "$WORK/cost"
phase cost
stop

echo "tenant-attack: $total failed"
[ "$total" -eq 0 ]
