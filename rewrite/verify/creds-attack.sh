#!/usr/bin/env bash
# The verifier's attacks on the credential file and on a token line's path. Kept as run.
#
# Usage: NGD=path/to/ngd verify/creds-attack.sh   (a test build: --features plain-listener)
#
# Starts ngd on the memory store on a free port from 27700 to 27799 and tries, each printed
# as "ok", "FAIL" (the claim broke) or "note" (printed for the report, not judged):
#
#   M. the index a tenant is shown, as a count of every tenant's writes; a token's own actor
#      and its tenant object read by identity;
#   N. a token line whose tenant is deleted and made again, after the next enrolment;
#   O. the credential file rewritten in place to the same length straight after a request;
#      a token removed and another added by `ngd token` straight after a request; a file with
#      a line that does not parse; a file deleted.
set -u
die() {
	echo "creds-attack.sh: $*" >&2
	exit 1
}
[ -n "${NGD:-}" ] && [ -x "$NGD" ] || die "NGD must name the built ngd"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/ngcreds.XXXXXX")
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

PORT="$PORT" ROOT_TOKEN="$ROOT_TOKEN" NGD="$NGD" TOKENS="$TOKENS" ERRLOG="$WORK/ngd.err" python3 -I - <<'PY'
import hashlib, http.client, json, os, subprocess, sys, time, urllib.parse

PORT, NGD, TOKENS, ERRLOG = int(os.environ["PORT"]), os.environ["NGD"], os.environ["TOKENS"], os.environ["ERRLOG"]
ROOT = os.environ["ROOT_TOKEN"]
failed = []
IMG = "docker.io/library/busybox:1.37"
MEM = 33554432


def call(token, method, path, query=None, body=None):
    url = path + ("?" + urllib.parse.urlencode(query) if query else "")
    data = None if body is None else json.dumps(body).encode()
    c = http.client.HTTPConnection("127.0.0.1", PORT, timeout=30)
    hs = {"Authorization": "Bearer " + token}
    if data is not None:
        hs["Content-Type"] = "application/json"
    c.request(method, url, body=data, headers=hs)
    r = c.getresponse()
    out = (r.status, r.read(), {k.lower(): v for k, v in r.getheaders() if k.lower() != "date"})
    c.close()
    return out


def apply(token, tenant, changes):
    return call(token, "POST", "/v1/apply", body={"tenant": tenant, "changeset": {"changes": changes}})


def setup(token_, tenant, changes):
    st, b, _ = apply(token_, tenant, changes)
    if st != 200:
        sys.exit(f"setup apply {tenant} {changes}: {st} {b[:400]!r}")
    return json.loads(b)


def put(kind, name, **fields):
    return {"op": "put", "kind": kind, "name": name, "fields": fields}


def mktoken(person, role, tenant, expires="never"):
    out = subprocess.run([NGD, "token", "add", TOKENS, person, role, tenant, expires], capture_output=True, text=True, check=True)
    return out.stdout.strip().splitlines()[-1]


def check(name, good, detail=""):
    print(("ok   " if good else "FAIL ") + name + (f": {detail}" if detail and not good else ""))
    if not good:
        failed.append(name)


def note(name, detail):
    print("note " + name + ": " + str(detail))


def same(name, a, b):
    check(name, a == b, f"{a[0]} {a[1][:240]!r} / {b[0]} {b[1][:240]!r}")


setup(ROOT, "root", [put("tenant", "pa"), put("tenant", "pb")])
alice, bob = mktoken("probe-alice", "admin", "root/pa"), mktoken("probe-bob", "admin", "root/pb")
wa = setup(alice, "root/pa", [put("workload", "w", image=IMG, memory=MEM)])
missing = "00000000-0000-7000-8000-000000000001"
KQ = {"tenant": "root/pa"}

print("== M. the index, and a token's own actor by identity")
i0 = json.loads(call(alice, "GET", "/v1/kinds", KQ)[1])["index"]
for i in range(3):
    setup(bob, "root/pb", [put("workload", f"m{i}", image=IMG, memory=MEM)])
i1 = json.loads(call(alice, "GET", "/v1/kinds", KQ)[1])["index"]
note("M1 the index alice is shown before and after bob's three writes in root/pb", (i0, i1))
obj = json.loads(call(alice, "GET", "/v1/object", {"tenant": "root/pa", "kind": "workload", "name": "w"})[1])
same("M2 alice reads her own actor by its identity: equals a missing identity", call(alice, "GET", "/v1/object", {"id": obj["writer_id"]}), call(alice, "GET", "/v1/object", {"id": missing}))
same("M2 alice reads her own tenant object by its identity (it lives in the root): equals a missing identity", call(alice, "GET", "/v1/object", {"id": obj["tenant_id"]}),
     call(alice, "GET", "/v1/object", {"id": missing}))
same("M2 history of her tenant object by identity: equals a missing identity", call(alice, "GET", "/v1/history", {"id": obj["tenant_id"]}), call(alice, "GET", "/v1/history", {"id": missing}))
same("M2 referrers of her own actor by identity: equals a missing identity", call(alice, "GET", "/v1/referrers", {"id": obj["writer_id"]}), call(alice, "GET", "/v1/referrers", {"id": missing}))

print("== N. a token line whose tenant is deleted and made again")
setup(ROOT, "root", [put("tenant", "pc")])
carl = mktoken("probe-carl", "admin", "root/pc")
check("N0 carl writes in root/pc", apply(carl, "root/pc", [put("workload", "old", image=IMG, memory=MEM)])[0] == 200)
apply(carl, "root/pc", [{"op": "delete", "kind": "workload", "name": "old"}])
dl = apply(ROOT, "root", [{"op": "delete", "kind": "tenant", "name": "pc"}])
check("N0 the root deletes root/pc", dl[0] == 200, str(dl[:2])[:200])
setup(ROOT, "root", [put("tenant", "pc")])
setup(ROOT, "root/pc", [put("workload", "new-owner", image=IMG, memory=MEM)])
r = call(carl, "GET", "/v1/objects", {"tenant": "root/pc", "kind": "workload"})
note("N1 carl's old token on the new root/pc, before any change to the credential file", r[0])
mktoken("probe-unrelated", "reader", "root/pb")
r = call(carl, "GET", "/v1/objects", {"tenant": "root/pc", "kind": "workload"})
w = apply(carl, "root/pc", [put("workload", "by-old-token", image=IMG, memory=MEM)])
note("N2 after an unrelated token is added: carl reads the new root/pc", (r[0], [o["name"] for o in json.loads(r[1])] if r[0] == 200 else r[1][:80]))
note("N2 after an unrelated token is added: carl writes in the new root/pc", (w[0], w[1][:120]))
check("N2 a line made for a tenant since deleted gives nothing on a new tenant of the same path", r[0] != 200 and w[0] != 200, f"read {r[0]}, write {w[0]}")

print("== O. the credential file")
vic = mktoken("probe-vic", "admin", "root/pa")
check("O0 the victim token reads", call(vic, "GET", "/v1/kinds", KQ)[0] == 200)
A = open(TOKENS, "rb").read()
h = hashlib.sha256(vic.encode()).hexdigest().encode()
assert A.count(h) == 1
B = A.replace(h, b"0" * 64)
assert len(A) == len(B)


def inplace(data):
    fd = os.open(TOKENS, os.O_WRONLY)
    os.write(fd, data)
    os.close(fd)
    return os.stat(TOKENS).st_mtime_ns


stale = lasting = wrong = 0
ticks = set()
N = 60
for i in range(N):
    ta = inplace(A)
    if call(vic, "GET", "/v1/kinds", KQ)[0] != 200:
        wrong += 1
    tb = inplace(B)
    got = call(vic, "GET", "/v1/kinds", KQ)[0]
    if got == 200:
        stale += 1
        ticks.add(tb - ta)
        time.sleep(0.3)
        if call(vic, "GET", "/v1/kinds", KQ)[0] == 200:
            lasting += 1
    time.sleep(0.02)
note("O1 the file rewritten in place to the same length straight after a request, its line's hash replaced",
     f"{N} rounds: the replaced token still read in {stale}, and still 0.3 s later in {lasting}; mtime diffs seen (ns): {sorted(ticks)[:5]}; not accepted while present: {wrong}")
check("O1 a token whose line is replaced in place stops reading", stale == 0, f"{stale} of {N} rounds; {lasting} still read 0.3 s later")
inplace(A)
time.sleep(0.05)
call(ROOT, "GET", "/v1/kinds", {"tenant": "root"})

stale2 = 0
N2 = 30
cur = vic
for i in range(N2):
    old = cur
    call(old, "GET", "/v1/kinds", KQ)
    subprocess.run([NGD, "token", "remove", TOKENS, old], check=True)
    cur = mktoken("probe-vic", "admin", "root/pa")
    if call(old, "GET", "/v1/kinds", KQ)[0] == 200:
        stale2 += 1
    time.sleep(0.02)
note("O2 `ngd token remove` then `ngd token add` straight after a request", f"{N2} rounds: the removed token still read in {stale2}")
check("O2 a token removed and replaced by the tool stops reading", stale2 == 0, f"{stale2} of {N2}")
vic = cur
check("O3 the victim token reads", call(vic, "GET", "/v1/kinds", KQ)[0] == 200)
good = open(TOKENS, "rb").read()
hv = hashlib.sha256(vic.encode()).hexdigest().encode()
without = b"".join(l for l in good.splitlines(keepends=True) if hv not in l)
time.sleep(0.05)
open(TOKENS, "wb").write(without + b"this line does not parse\n")
time.sleep(0.05)
r1, r2 = call(vic, "GET", "/v1/kinds", KQ), apply(vic, "root/pa", [put("workload", "after-removal", image=IMG, memory=MEM)])
note("O3 the victim line removed by an edit that leaves one bad line: read, write", (r1[0], r2[0], r2[1][:100]))
check("O3 a token removed from a file with a line that does not parse stops working", r1[0] == 401 and r2[0] == 401, f"read {r1[0]}, write {r2[0]}")
note("O3 what ngd logged about the file", (open(ERRLOG).read()[-300:] or "nothing"))
open(TOKENS, "wb").write(without)
time.sleep(0.05)
check("O3 with the bad line taken out the token is still refused", call(vic, "GET", "/v1/kinds", KQ)[0] == 401)
open(TOKENS, "wb").write(good)
time.sleep(0.05)
check("O4 the victim token reads again", call(vic, "GET", "/v1/kinds", KQ)[0] == 200)
os.rename(TOKENS, TOKENS + ".gone")
time.sleep(0.05)
r1, r2 = call(vic, "GET", "/v1/kinds", KQ), apply(vic, "root/pa", [put("workload", "after-delete", image=IMG, memory=MEM)])
note("O4 the credential file deleted: read, write", (r1[0], r2[0], r2[1][:100]))
check("O4 with the credential file deleted no token works", r1[0] == 401 and r2[0] == 401, f"read {r1[0]}, write {r2[0]}")
note("O4 what ngd logged about the file", (open(ERRLOG).read()[-300:] or "nothing"))
os.rename(TOKENS + ".gone", TOKENS)

print(f"attack: {len(failed)} failed" + (": " + "; ".join(failed) if failed else ""))
PY
rc=$?
if [ -s "$WORK/ngd.err" ]; then
	echo "ngd's errors:"
	tail -20 "$WORK/ngd.err"
fi
exit $rc
