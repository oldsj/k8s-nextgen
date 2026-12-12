#!/usr/bin/env bash
# carry-forward.sh: does this tree's release open a store an earlier release made? It builds
# the binary of an earlier commit and this tree's, makes a store with content under the old
# one with a fake node, stops it, starts this tree's binary on it, and reports one of two
# outcomes, each with its checks:
#
#   CARRIED   one finalize entry; the store entries before it unchanged, byte for byte; every
#             object, every secret's description and every decision reads back, as of the old
#             store's last index, the same JSON as under the old release but for fields the new
#             release added (each printed with its value) and the kind revision it reads as;
#             history still reads the old entries; no instance is started again on the fake
#             node, which stays connected through it; the old binary then refuses the carried
#             store and writes no store entry.
#   REFUSED   by which code and words; the store's entries unchanged, byte for byte.
#
#   scripts/carry-forward.sh [--from COMMIT] [--expect carried|refused]
#   OLD_BIN=PATH OLD_RELEASE=N NEW_BIN=PATH NEW_RELEASE=N scripts/carry-forward.sh   # prebuilt
#
# --from COMMIT: the earlier commit. Default: the newest commit on CARRY_BASE (default main)
# whose internal/release/release.go names a release below the tree's. It walks the commits that
# changed release.go on CARRY_BASE, newest first; the first that names a lower release is the
# one after which the tree's release began, and the commit before the next newer change (its
# parent) is the newest of the lower release. When COMMIT names the tree's own release, it
# prints "SAME: ..." and exits 0: the seed pin (debug seed --check) holds a release's seed
# fixed, so two commits of one release make the same store. With --expect, the other outcome
# fails the run. It exits 0 when every check of the outcome holds, 1 otherwise. It needs bash,
# git, go and python3, writes only under a temporary folder (kept on failure, or with KEEP=1),
# and never touches a machine.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
FROM="" EXPECT="" BASE=${CARRY_BASE:-main}
while [ $# -gt 0 ]; do
	case $1 in
	--from) FROM=${2:?--from needs a commit}; shift 2 ;;
	--expect) EXPECT=${2:?--expect needs carried or refused}; shift 2 ;;
	*) echo "usage: scripts/carry-forward.sh [--from COMMIT] [--expect carried|refused]" >&2; exit 1 ;;
	esac
done
case $EXPECT in "" | carried | refused) ;; *) echo "--expect is carried or refused" >&2; exit 1 ;; esac

say() { printf '%s\n' "$*"; }
T0=$(date +%s)
WORK=$(mktemp -d "$TMPROOT/carry-forward.XXXXXX")
D=$WORK/store A=$WORK/agent TOK=$WORK/tokens NODE=fake-a
PID="" NPID="" FAILS=0 OUT="" CODE=0
cleanup() {
	for p in $NPID $PID; do kill -TERM "$p" 2>/dev/null; done
	sleep 0.3
	for p in $NPID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	if [ "$FAILS" = 0 ] && [ "${KEEP:-}" != 1 ]; then rm -rf "$WORK"; else say "work directory kept: $WORK"; fi
}
trap cleanup EXIT
die() { say "FAIL: $*"; FAILS=$((FAILS + 1)); exit 1; }
pass() { say "PASS $*"; }
bad() { say "FAIL $*"; FAILS=$((FAILS + 1)); }
check() { # check TEXT COMMAND...: PASS TEXT when the command holds, else FAIL TEXT
	local t=$1
	shift
	if "$@" >/dev/null 2>&1; then pass "$t"; else bad "$t"; fi
}

# ---- the two binaries -------------------------------------------------------------------------
release_in() { sed -n 's/^const Version = \([0-9][0-9]*\)$/\1/p'; }
if [ -n "${OLD_BIN:-}" ] || [ -n "${NEW_BIN:-}" ]; then
	OLD=${OLD_BIN:?OLD_BIN, OLD_RELEASE, NEW_BIN and NEW_RELEASE go together} NEW=${NEW_BIN:?}
	RF=${OLD_RELEASE:?} RT=${NEW_RELEASE:?}
	say "prebuilt: old $OLD (release $RF), new $NEW (release $RT)"
else
	TOP=$(git -C "$ROOT" rev-parse --show-toplevel) || die "not in a git repository"
	REL=experiments/first-build/internal/release/release.go
	RT=$(release_in <"$ROOT/internal/release/release.go")
	at_rel() { git -C "$TOP" show "$1:$REL" 2>/dev/null | release_in; }
	if [ -z "$FROM" ]; then
		NEWER=""
		for c in $(git -C "$TOP" log --format=%H "$BASE" -- "$REL"); do
			v=$(at_rel "$c")
			if [ -n "$v" ] && [ "$v" -lt "$RT" ]; then
				if [ -n "$NEWER" ]; then FROM=$(git -C "$TOP" rev-parse "$NEWER^"); else FROM=$(git -C "$TOP" rev-parse "$BASE"); fi
				break
			fi
			NEWER=$c
		done
		[ -n "$FROM" ] || die "no commit on $BASE names a release below $RT"
		say "the earlier commit: $(git -C "$TOP" log -1 --format='%h %s' "$FROM" | cut -c1-90) (the newest on $BASE below release $RT; --from to choose)"
	fi
	FROM=$(git -C "$TOP" rev-parse --verify "$FROM^{commit}") || die "no commit $FROM"
	RF=$(at_rel "$FROM")
	[ -n "$RF" ] || die "commit $FROM has no $REL"
	if [ "$RF" = "$RT" ]; then
		say "SAME: commit ${FROM:0:12} and this tree are both release $RT: a release's seed is pinned (debug seed --check), so there is no store change to carry; nothing run"
		exit 0
	fi
	[ "$RF" -lt "$RT" ] || die "commit ${FROM:0:12} is release $RF, above this tree's $RT"
	say "old: commit ${FROM:0:12}, release $RF; new: this tree, release $RT"
	mkdir -p "$WORK/oldsrc"
	git -C "$TOP" archive "$FROM" experiments/first-build | tar -x -C "$WORK/oldsrc" || die "git archive $FROM"
	OLD=$WORK/nextgen-old NEW=$WORK/nextgen-new
	(cd "$WORK/oldsrc/experiments/first-build" && nice -n 19 go build -p 2 -o "$OLD" ./cmd/nextgen) || die "building the old binary"
	(cd "$ROOT" && nice -n 19 go build -p 2 -o "$NEW" ./cmd/nextgen) || die "building this tree's binary"
	rm -rf "$WORK/oldsrc"
fi

# ---- helpers ----------------------------------------------------------------------------------
start_server() { # start_server BINARY: start it on D and wait for its address, or for it to exit
	local i=0
	rm -f "$D/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$1" server --dir "$D" --tokens "$TOK" --secret-key "$WORK/secrets.key" >>"$D.out" 2>>"$D.err" &
	PID=$!
	until [ -f "$D/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || { wait "$PID" 2>/dev/null; PID=""; return 1; }
		i=$((i + 1))
		[ $i -gt 300 ] && die "server not ready within 30 s"
		sleep 0.1
	done
}
stop_server() { kill -TERM "$PID" 2>/dev/null; wait "$PID" 2>/dev/null; PID=""; }
nx() { OUT=$(NEXTGEN_TOKEN=$TOWNER "$CLI" "$@" --dir "$D" 2>&1); CODE=$?; }
entries() { "$NEW" log read --dir "$D" --from 1 | grep '"entry":' | sed 's/"term":[0-9]*,//'; }
put_json() { printf '%s\n' "$2" >"$WORK/$1.json"; printf '%s' "$WORK/$1.json"; }
apply() { # apply LABEL TENANT JSON: plan, then apply; a refusal by plan is said and skipped
	local f
	f=$(put_json "$1" "$3")
	nx plan -f "$f" --tenant "$2"
	if [ "$CODE" != 0 ]; then
		say "    skipped $1: release $RF refuses it at plan: $(say "$OUT" | grep -o 'error\[[A-Z0-9]*\][^;]*' | head -1 | cut -c1-140)"
		return 1
	fi
	nx apply -f "$f" --tenant "$2"
	[ "$CODE" = 0 ] || die "release $RF planned $1 and then refused its apply: $OUT"
	say "    $1: applied"
}

cat >"$WORK/dump.py" <<'PY'
# dump.py ADDR TOKEN AT OUT: every object of every kind in every tenant as of AT, each
# secret's description, each decision and each object's history up to AT, one "key<TAB>json"
# line each, as the API gives them. AT "-" reads objects and secrets now, and nothing else.
import json, sys, urllib.request, urllib.parse
addr, tok, at, out = sys.argv[1:5]
def get(path, **q):
    if q.get("at") == "-":
        del q["at"]
    r = urllib.request.Request("http://%s%s?%s" % (addr, path, urllib.parse.urlencode(q)), headers={"Authorization": "Bearer " + tok})
    try:
        with urllib.request.urlopen(r, timeout=20) as f:
            return json.loads(f.read())
    except urllib.error.HTTPError as e:
        return {"error": e.code, "body": e.read().decode()[:300]}
def idx(s):  # an index as "G.I" or "I": its I
    return int(str(s).split(".")[-1])
lines = {}
kinds = sorted(o["name"] for o in get("/v1/objects", tenant="root", kind="kind", at=at))
tenants, todo = [], ["root"]
while todo:
    t = todo.pop(0)
    tenants.append(t)
    for o in get("/v1/objects", tenant=t, kind="tenant", at=at):
        c = t + "/" + o["name"]
        if o["name"] != "root" and c not in tenants and c not in todo and len(tenants) < 50:
            todo.append(c)
ids = []
for t in tenants:
    for k in kinds:
        objs = get("/v1/objects", tenant=t, kind=k, at=at)
        if isinstance(objs, dict):
            continue
        for o in objs:
            o.pop("read_point", None)
            lines["object %s %s %s" % (t, k, o["name"])] = o
            ids.append(o["id"])
    sl = get("/v1/secret/list", tenant=t)
    for s in (sl if isinstance(sl, list) else []):
        n = s.get("name") if isinstance(s, dict) else s
        lines["secret %s %s" % (t, n)] = get("/v1/secret/show", tenant=t, name=n)
after, a = "", idx(at) if at != "-" else 0
while at != "-":
    q = {"after": after} if after else {}
    ds = get("/v1/decisions", **q)
    if not isinstance(ds, list) or not ds:
        break
    for d in ds:
        if idx(d["index"]) <= a:
            lines["decision %s" % d["index"]] = d
    if len(ds) < 1000:
        break
    after = ds[-1]["index"]
for i in (ids if at != "-" else []):
    h = get("/v1/history", id=i)
    if isinstance(h, list):
        lines["history %s" % i] = [x for x in h if idx(x["index"]) <= a]
with open(out, "w") as f:
    for k in sorted(lines):
        f.write(k + "\t" + json.dumps(lines[k], sort_keys=True) + "\n")
PY

cat >"$WORK/compare.py" <<'PY'
# compare.py OLD NEW [declared]: the same key reads the same JSON but for the new release's additions: a
# field (by identity) the old object did not have, a key inside a record the old record did not
# have, and the kind revision an object reads as (kind_rev, describes). Prints each added field
# once per kind with the values it read, each difference, and a last line "compared N differing M".
# With "declared", only objects of a declared kind and secrets are compared (a live read, where
# the runtime kinds move on).
import json, sys
def load(p):
    return dict(l.rstrip("\n").split("\t", 1) for l in open(p) if "\t" in l)
a, b = load(sys.argv[1]), load(sys.argv[2])
if sys.argv[3:] == ["declared"]:
    declared = set()
    for k, v in a.items():
        if k.startswith("object root kind "):
            if any(f["name"] == "class" and f["value"] == "declared" for f in json.loads(v)["fields"]):
                declared.add(k.split(" ")[3])
    a = {k: v for k, v in a.items() if k.startswith("secret ") or (k.startswith("object ") and k.split(" ")[2] in declared and k.split(" ")[2] != "kind")}
added, diffs = {}, []
def strip(o, n, where):
    # returns n with what the old o lacks removed, recording what was removed
    if isinstance(o, dict) and isinstance(n, dict):
        out = {}
        for k, v in n.items():
            if k in ("kind_rev", "describes"):
                continue
            if k not in o:
                added.setdefault("%s key %s" % (where, k), set()).add(json.dumps(v, sort_keys=True))
                continue
            out[k] = strip(o[k], v, where)
        return out
    if isinstance(o, list) and isinstance(n, list):
        if o and all(isinstance(x, dict) and "id" in x and "name" in x and "value" in x for x in o + n):
            have = {x["id"] for x in o}
            ob = {x["id"]: x for x in o}
            out = []
            for x in n:
                if x["id"] not in have:
                    added.setdefault("%s field %s (id %s)" % (where, x["name"], x["id"]), set()).add(json.dumps(x["value"], sort_keys=True))
                    continue
                out.append(strip(ob[x["id"]], x, where))
            return out
        return [strip(x, y, where) for x, y in zip(o, n)] + n[len(o):]
    return n
def clean(o):
    if isinstance(o, dict):
        return {k: clean(v) for k, v in o.items() if k not in ("kind_rev", "describes")}
    if isinstance(o, list):
        return [clean(x) for x in o]
    return o
for k in sorted(a):
    if k not in b:
        diffs.append("MISSING " + k)
        continue
    x, y = json.loads(a[k]), json.loads(b[k])
    where = k.split(" ")[2] if k.startswith("object ") else k.split(" ")[0]
    if clean(x) != strip(x, y, where):
        diffs.append("DIFFERS %s\n      old %s\n      new %s" % (k, json.dumps(clean(x), sort_keys=True)[:400], json.dumps(strip(x, y, where), sort_keys=True)[:400]))
for k in sorted(added):
    print("ADDED %s = %s" % (k, ", ".join(sorted(added[k]))[:200]))
for d in diffs:
    print(d)
print("compared %d differing %d" % (len(a), len(diffs)))
PY

# ---- a store with content, under the old release -----------------------------------------------
say "== a store made by release $RF"
TOWNER=$("$OLD" token add --file "$TOK" --person owner --role admin | tail -1)
"$OLD" token add --file "$TOK" --node "$NODE" | tail -1 >"$WORK/token.node"
"$OLD" token add --file "$TOK" --person ta --role admin --tenant a >/dev/null || say "    (release $RF cannot add a token on tenant a)"
mkdir -p "$D" "$A"
CLI=$OLD
start_server "$OLD" || die "release $RF did not start on a fresh store: $(tail -3 "$D.err")"
"$OLD" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$NODE" --token "$(cat "$WORK/token.node")" --dir "$A" \
	--script "web=listen:8080,filed=listen:8080,done=exit:0,held=listen:8080,api=listen:8080" >>"$WORK/fake.log" 2>&1 &
NPID=$!
W='"image": "docker.io/library/busybox:1.37", "user": "1000", "ports": [{"port": 8080}]'
apply tenants root '{"changes": [{"op": "put", "kind": "tenant", "name": "a", "fields": {"description": "made by carry-forward.sh"}},
 {"op": "put", "kind": "tenant", "name": "b", "fields": {"description": "made by carry-forward.sh"}}]}' || die "release $RF refused two tenants"
apply budget root '{"changes": [{"op": "put", "kind": "tenant", "name": "a", "fields": {"description": "made by carry-forward.sh", "write_budget": 600000}}]}'
nx secret set app --tenant a <<<"not-a-real-secret"
[ "$CODE" = 0 ] && say "    secret app in a: set" || say "    secret app: $OUT"
nx secret set app --tenant a <<<"not-a-real-secret-2"
nx secret set tsig --tenant root <<<"bm90LWEtcmVhbC10c2lnLWtleQ=="
apply edge root '{"changes": [{"op": "put", "kind": "domain", "name": "cf", "fields": {"domain": "cf.example.com", "dns": "rfc2136", "credential": "tsig", "dns_server": "127.0.0.1:1", "dns_key_name": "k", "directory": "https://127.0.0.1:1/directory"}},
 {"op": "put", "kind": "gateway", "name": "home", "fields": {"node": "'$NODE'", "address": "192.0.2.10"}}]}'
apply apps a '{"changes": [{"op": "put", "kind": "volume", "name": "data", "fields": {"class": "pinned", "size": "64Mi"}},
 {"op": "put", "kind": "workload", "name": "web", "fields": {'"$W"', "env": {"MODE": "one"}, "secrets": [{"secret": "app", "path": "/run/secrets/app"}], "mounts": [{"volume": "data", "path": "/data"}]}},
 {"op": "put", "kind": "workload", "name": "api", "fields": {'"$W"', "calls": ["web"]}},
 {"op": "put", "kind": "workload", "name": "done", "fields": {"image": "docker.io/library/busybox:1.37", "user": "1000", "lifecycle": "job"}}]}' || die "release $RF refused the apps"
apply files a '{"changes": [{"op": "put", "kind": "workload", "name": "filed", "fields": {'"$W"', "files": [{"path": "/etc/app/conf", "text": "key = value\n", "mode": "0440"}]}}]}'
apply held a '{"changes": [{"op": "put", "kind": "workload", "name": "held", "fields": {'"$W"', "hold": "recovering"}}]}'
apply route a '{"changes": [{"op": "put", "kind": "route", "name": "web", "fields": {"host": "web.cf.example.com", "to": "web", "port": 8080, "who": "public", "gateway": "home"}}]}'
apply change a '{"changes": [{"op": "put", "kind": "workload", "name": "web", "fields": {'"$W"', "env": {"MODE": "two"}, "secrets": [{"secret": "app", "path": "/run/secrets/app"}], "mounts": [{"volume": "data", "path": "/data"}]}}]}'
apply gone b '{"changes": [{"op": "put", "kind": "workload", "name": "gone", "fields": {"image": "docker.io/library/busybox:1.37", "user": "1000", "lifecycle": "job"}}]}'
nx delete workload gone --tenant b
# wait for the instances, then for the store to be quiet
for i in $(seq 120); do
	nx list instance --tenant a
	[ "$(say "$OUT" | grep -c .)" -ge 3 ] && break
	sleep 0.5
done
sleep 4
nx list instance --tenant a; I0=$OUT
nx status --field last; IDX=$OUT
ADDR=$(cat "$D/nextgen.addr")
python3 -I "$WORK/dump.py" "$ADDR" "$TOWNER" "$IDX" "$WORK/old.dump" || die "reading the old store through the API"
say "    the store as of index $IDX: $(grep -c '^object ' "$WORK/old.dump") objects, $(grep -c '^secret ' "$WORK/old.dump") secrets, $(grep -c '^decision ' "$WORK/old.dump") decisions; instances in a: $(say "$I0" | grep -c .)"
stop_server
E0=$(entries)
say "    release $RF stopped: $(say "$E0" | grep -c .) store entries; the fake node of release $RF stays running"

# ---- the new release on it ----------------------------------------------------------------------
say "== release $RT starts on it"
n0=$(wc -l <"$D.out") e0=$(wc -l <"$D.err")
if start_server "$NEW"; then
	OUTCOME=CARRIED
else
	OUTCOME=REFUSED
fi
say "$OUTCOME: release $RT on a store of release $RF"
case $EXPECT in "" | "$(printf '%s' "$OUTCOME" | tr A-Z a-z)") ;; *) bad "the outcome is $OUTCOME, --expect $EXPECT" ;; esac

if [ "$OUTCOME" = REFUSED ]; then
	WHY=$({ tail -n +$((n0 + 1)) "$D.out"; tail -n +$((e0 + 1)) "$D.err"; } | grep -o 'error\[[A-Z0-9]*\].*' | head -3)
	say "    it said: $({ tail -n +$((n0 + 1)) "$D.out"; tail -n +$((e0 + 1)) "$D.err"; } | grep -m1 'refuses this store\|nextgen server:' | cut -c1-200)"
	say "$WHY" | sed 's/^/      /' | cut -c1-300
	check "refused by name: $(say "$WHY" | grep -o 'error\[[A-Z0-9]*\]' | sort -u | tr '\n' ' ')" [ -n "$WHY" ]
	check "the store's entries are unchanged, byte for byte ($(say "$E0" | grep -c .) entries)" [ "$(entries)" = "$E0" ]
	check "no finalize entry" [ "$("$NEW" log read --dir "$D" --from 1 | grep -c '"type":"finalize"')" = 0 ]
else
	CLI=$NEW
	sed -n "$((n0 + 1)),\$p" "$D.out" | sed -n '/brings this store forward/,/finalize written/p' | sed 's/^/    /' | cut -c1-200
	check "one finalize entry in the log" [ "$("$NEW" log read --dir "$D" --from 1 | grep -c '"type":"finalize"')" = 1 ]
	E1=$(entries)
	check "the $(say "$E0" | grep -c .) store entries before it are unchanged, byte for byte" [ "$(say "$E1" | head -n "$(say "$E0" | grep -c .)")" = "$E0" ]
	nx status --field cluster_version
	check "cluster version $RT (got $OUT)" [ "$OUT" = "$RT" ]
	nx status --field failed_entries
	check "no failed entry (got $OUT)" [ "$OUT" = 0 ]
	sleep 5 # the fake node reconnects
	python3 -I "$WORK/dump.py" "$(cat "$D/nextgen.addr")" "$TOWNER" "$IDX" "$WORK/new.dump" || die "reading the carried store through the API"
	python3 -I "$WORK/compare.py" "$WORK/old.dump" "$WORK/new.dump" >"$WORK/compare.out"
	grep '^ADDED' "$WORK/compare.out" | sed 's/^/    /'
	grep -v '^ADDED\|^compared' "$WORK/compare.out" | head -20 | sed 's/^/    /'
	check "every object, secret description, decision and history read as of index $IDX is the same as under release $RF but for added fields ($(tail -1 "$WORK/compare.out"))" grep -q 'differing 0$' "$WORK/compare.out"
	python3 -I "$WORK/dump.py" "$(cat "$D/nextgen.addr")" "$TOWNER" - "$WORK/live.dump" || die "reading the carried store through the API"
	python3 -I "$WORK/compare.py" "$WORK/old.dump" "$WORK/live.dump" declared >"$WORK/live.out"
	grep '^ADDED' "$WORK/live.out" | sed 's/^/    /'
	grep -v '^ADDED\|^compared' "$WORK/live.out" | head -20 | sed 's/^/    /'
	check "every declared object and secret description read now is the same as under release $RF but for the added fields above ($(tail -1 "$WORK/live.out"))" grep -q 'differing 0$' "$WORK/live.out"
	nx list instance --tenant a
	check "the instances in a are the same after the raise, none started again ($(say "$I0" | grep -c .) lines)" [ "$OUT" = "$I0" ]
	check "the fake node stayed up and reconnected" kill -0 "$NPID"
	kill -TERM "$NPID" 2>/dev/null; wait "$NPID" 2>/dev/null; NPID=""
	stop_server
	E2=$(entries)
	if start_server "$OLD"; then
		bad "release $RF serves the carried store"
		stop_server
	else
		pass "release $RF refuses the carried store: $(tail -1 "$D.err" | cut -c1-200)"
	fi
	check "and writes no store entry to it" [ "$(entries)" = "$E2" ]
fi

say ""
if [ "$FAILS" = 0 ]; then
	say "PASS carry-forward: $OUTCOME, release $RT on a store of release $RF, in $(($(date +%s) - T0)) s"
else
	say "FAIL carry-forward: $OUTCOME with $FAILS failed checks, in $(($(date +%s) - T0)) s"
	exit 1
fi
