#!/usr/bin/env bash
# carry-forward.sh: does this tree's release open a store an earlier release made? It builds
# the binary of an earlier commit and this tree's, makes a store with content under the old
# one with a fake node, stops it, starts this tree's binary on it, and reports one of two
# outcomes, each with its checks:
#
#   F.0       before the raise: `debug release-plan` refuses the directory while a server of the
#             old release uses it; on a copy of the stopped store's directory it prints the plan
#             and the raise then prints the same lines (or the same refusal), the copy's store
#             entries are unchanged with no finalize entry, and the store itself is not touched.
#   CARRIED   F.1 one finalize entry; the store entries before it unchanged, byte for byte.
#             F.2 every object, every secret's description and every decision reads back, as of
#             the old store's last index, the same JSON as under the old release but for fields
#             the new release added (each printed with its value) and the kind revision it
#             reads as; history still reads the old entries; read now, every declared object
#             but the controllers' declarations reads the same.
#             F.3 `controllers --order` and `controllers` (each declaration's revision aside)
#             print what they print on a fresh store of the new release, made in the same run,
#             and each declaration holds the same fields, byte for byte.
#             F.4 when the new release has controller:sign-in and controller:backups: a gateway
#             with a sign-in host gets the sign-in key, and a backup target gets volume a/data
#             a run, which the new release's fake node, taking over the node's directory, is
#             sent; no controller reads what its declaration does not name.
#             F.5 no instance is started again: the instance list, and the fake node's running
#             instances with their identities, generations and start times, are the same
#             through the raise and the fake node's change of binary.
#             F.6 the old binary then refuses the carried store and writes no store entry.
#             F.7 a second store, made by the old release, in which a person added a string
#             field to a root kind under the name of a field the new release adds to it, is
#             refused by name; nothing is written, and the old binary still opens it. Before,
#             release-plan on a copy exits 2 with the lines the server then refuses it with.
#             F.8 with --also-from COMMIT, once every check above holds: a store made at COMMIT,
#             of a release older than the old one, is carried straight to the new release, by
#             this script run again on COMMIT's binary and this run's new one, every check of
#             its own CARRIED holding (a release skipped: both releases' changes in one finalize
#             entry).
#   REFUSED   by which code and words; the store's entries unchanged, byte for byte.
#
#   scripts/carry-forward.sh [--from COMMIT] [--expect carried|refused] [--also-from COMMIT]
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
FROM="" EXPECT="" ALSO="" BASE=${CARRY_BASE:-main}
while [ $# -gt 0 ]; do
	case $1 in
	--from) FROM=${2:?--from needs a commit}; shift 2 ;;
	--expect) EXPECT=${2:?--expect needs carried or refused}; shift 2 ;;
	--also-from) ALSO=${2:?--also-from needs a commit}; shift 2 ;;
	*) echo "usage: scripts/carry-forward.sh [--from COMMIT] [--expect carried|refused] [--also-from COMMIT]" >&2; exit 1 ;;
	esac
done
case $EXPECT in "" | carried | refused) ;; *) echo "--expect is carried or refused" >&2; exit 1 ;; esac

say() { printf '%s\n' "$*"; }
T0=$(date +%s)
WORK=$(mktemp -d "$TMPROOT/carry-forward.XXXXXX")
D=$WORK/store A=$WORK/agent TOK=$WORK/tokens NODE=fake-a
D7=$WORK/store2 # a second store: a fresh one of the new release (F.3), then one it refuses (F.7)
PID="" NPID="" FPID="" FAILS=0 OUT="" CODE=0
cleanup() {
	for p in $NPID $PID $FPID; do kill -TERM "$p" 2>/dev/null; done
	sleep 0.3
	for p in $NPID $PID $FPID; do kill -9 "$p" 2>/dev/null; done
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
	NEXTGEN_TEST_HOOKS=1 "$1" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >>"$D.out" 2>>"$D.err" &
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
entries_of() { "$NEW" log read --dir "$1" --from 1 | grep '"entry":' | sed 's/"term":[0-9]*,//'; }
tree_sum() { (cd "$1" && find . -type f | LC_ALL=C sort | xargs shasum -a 256) | shasum -a 256; }
said_by_server() { # said_by_server N E: the plan the server printed after line N of its output, and its refusal after line E of its errors
	tail -n +$(($1 + 1)) "$D.out" | sed -En '/brings this store forward|refuses this store/,/finalize written/p' | grep -E '^  |^release '
	tail -n +$(($2 + 1)) "$D.err" | sed -n 's/^nextgen server: //p'
}
said_by_plan() { # said_by_plan FILE: release-plan's output in the server's words, its last line (what opening changed) left out
	sed '$d' "$1" | sed 's/ would bring this store forward / brings this store forward /; s/; nothing is written here\. The plan:$/. The plan:/'
}
release_plan() { # release_plan DIR OUTFILE: release-plan on a copy of DIR (DIR.copy); sets PCODE; F.0's copy checks
	local h0 c0
	h0=$(tree_sum "$1")
	rm -rf "$1.copy"
	cp -Rp "$1" "$1.copy"
	c0=$(entries_of "$1.copy")
	"$NEW" debug release-plan --dir "$1.copy" >"$2" 2>&1
	PCODE=$?
	sed 's/^/    release-plan: /' "$2" | cut -c1-200
	check "$3 the copy's $(say "$c0" | grep -c .) store entries are unchanged, byte for byte, and it holds no finalize entry" \
		[ "$(entries_of "$1.copy")" = "$c0" -a "$("$NEW" log read --dir "$1.copy" --from 1 | grep -c '"type":"finalize"')" = 0 ]
	check "$3 the store's own directory was not touched (every file's SHA-256 the same)" [ "$(tree_sum "$1")" = "$h0" ]
	rm -rf "$1.copy"
}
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
kindput() { # kindput KIND FIELD: root's kind KIND as it reads, put back with a string field FIELD added
	local cl cv cp dg fs
	nx get kind "$1" --tenant root --field class; cl=$OUT
	nx get kind "$1" --tenant root --field converges; cv=$OUT
	nx get kind "$1" --tenant root --field copies; cp=$OUT
	nx get kind "$1" --tenant root --field diagnoses; dg=$OUT
	nx get kind "$1" --tenant root --field fields
	fs=$(say "$OUT" | sed 's/]$/,{"name":"'"$2"'","type":{"base":"string","max_len":64},"default":"","effect":"live"}]/')
	printf '{"changes": [{"op": "put", "kind": "kind", "name": "%s", "fields": {"class": "%s", "converges": "%s", "copies": %s, "diagnoses": %s, "fields": %s}}]}\n' \
		"$1" "$cl" "$cv" "$cp" "$dg" "$fs"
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
    # The controllers' declarations are the new release's after a raise: decls.py holds them to
    # a fresh store's (F.3).
    a = {k: v for k, v in a.items() if k.startswith("secret ") or (k.startswith("object ") and k.split(" ")[2] in declared and k.split(" ")[2] not in ("kind", "controller"))}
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

cat >"$WORK/decls.py" <<'PY'
# decls.py FRESH CARRIED: each controller's declaration (object root controller NAME) in two
# dumps, compared by its fields, byte for byte as JSON; prints each difference and a last line
# "compared N differing M".
import json, sys
def load(p):
    return dict(l.rstrip("\n").split("\t", 1) for l in open(p) if "\t" in l)
a, b = load(sys.argv[1]), load(sys.argv[2])
pick = lambda d: {k.split(" ")[3]: json.dumps(json.loads(v)["fields"], sort_keys=True) for k, v in d.items() if k.startswith("object root controller ")}
fa, fb = pick(a), pick(b)
diffs = ["MISSING %s" % n for n in sorted(set(fa) - set(fb))] + ["EXTRA %s" % n for n in sorted(set(fb) - set(fa))]
diffs += ["DIFFERS %s\n      fresh   %s\n      carried %s" % (n, fa[n][:300], fb[n][:300]) for n in sorted(set(fa) & set(fb)) if fa[n] != fb[n]]
for d in diffs:
    print(d)
print("compared %d differing %d" % (len(fa), len(diffs)))
PY

cat >"$WORK/inst.py" <<'PY'
# inst.py FILE: the fake node's running instances in its instances.json, one line each:
# name, instance identity, generation, and the wall time its execution was assigned.
import json, sys
d = json.load(open(sys.argv[1]))
for r in sorted(d.get("instances") or [], key=lambda r: r["assignment"]["name"]):
    if r.get("stopped_at") is None:
        a = r["assignment"]
        print(a["name"], a["instance"], a["generation"], r.get("start"))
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
# F.0 release-plan refuses a directory a server is using, by the store's lock.
"$NEW" debug release-plan --dir "$D" >"$WORK/plan.inuse" 2>&1
PCODE=$?
sed 's/^/    release-plan: /' "$WORK/plan.inuse" | cut -c1-200
check "F.0 release-plan refuses the directory release $RF's server is using, and says to copy it (exit $PCODE)" \
	[ "$PCODE" = 1 -a "$(grep -c 'a server is using .*copy the directory first' "$WORK/plan.inuse")" = 1 ]
stop_server
E0=$(entries)
sleep 1 # the fake node writes its state
python3 -I "$WORK/inst.py" "$A/instances.json" >"$WORK/inst.old"
say "    release $RF stopped: $(say "$E0" | grep -c .) store entries; the fake node of release $RF stays running, with $(grep -c . "$WORK/inst.old") instances"
# F.0 Before the raise: release $RT's plan for the store, read on a copy of its directory.
release_plan "$D" "$WORK/plan.out" F.0
P0CODE=$PCODE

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
	said_by_server "$n0" "$e0" >"$WORK/said.server"
	said_by_plan "$WORK/plan.out" >"$WORK/said.plan"
	diff "$WORK/said.plan" "$WORK/said.server" | head -10 | sed 's/^/    /'
	check "F.0 release-plan on the copy exited 2 (got $P0CODE) and printed the $(grep -c . "$WORK/said.server") lines the server refused the store with, line for line" \
		[ "$P0CODE" = 2 -a -s "$WORK/said.server" -a "$(cmp -s "$WORK/said.plan" "$WORK/said.server" && echo same)" = same ]
else
	CLI=$NEW
	# F.1 One finalize entry, after the old entries, which are unchanged.
	sed -n "$((n0 + 1)),\$p" "$D.out" | sed -n '/brings this store forward/,/finalize written/p' | sed 's/^/    /' | cut -c1-200
	check "F.1 one finalize entry in the log" [ "$("$NEW" log read --dir "$D" --from 1 | grep -c '"type":"finalize"')" = 1 ]
	said_by_server "$n0" "$e0" >"$WORK/said.server"
	said_by_plan "$WORK/plan.out" >"$WORK/said.plan"
	diff "$WORK/said.plan" "$WORK/said.server" | head -10 | sed 's/^/    /'
	check "F.0 release-plan on the copy exited 0 (got $P0CODE) and printed the $(grep -c . "$WORK/said.server") lines of the plan the raise then printed, line for line" \
		[ "$P0CODE" = 0 -a -s "$WORK/said.server" -a "$(cmp -s "$WORK/said.plan" "$WORK/said.server" && echo same)" = same ]
	E1=$(entries)
	check "F.1 the $(say "$E0" | grep -c .) store entries before it are unchanged, byte for byte" [ "$(say "$E1" | head -n "$(say "$E0" | grep -c .)")" = "$E0" ]
	nx status --field cluster_version
	check "F.1 cluster version $RT (got $OUT)" [ "$OUT" = "$RT" ]
	nx status --field failed_entries
	check "F.1 no failed entry (got $OUT)" [ "$OUT" = 0 ]
	sleep 5 # the fake node reconnects
	# F.2 Every read of what existed, as of the old store's last index and now.
	python3 -I "$WORK/dump.py" "$(cat "$D/nextgen.addr")" "$TOWNER" "$IDX" "$WORK/new.dump" || die "reading the carried store through the API"
	python3 -I "$WORK/compare.py" "$WORK/old.dump" "$WORK/new.dump" >"$WORK/compare.out"
	grep '^ADDED' "$WORK/compare.out" | sed 's/^/    /'
	grep -v '^ADDED\|^compared' "$WORK/compare.out" | head -20 | sed 's/^/    /'
	check "F.2 every object, secret description, decision and history read as of index $IDX is the same as under release $RF but for added fields ($(tail -1 "$WORK/compare.out"))" grep -q 'differing 0$' "$WORK/compare.out"
	python3 -I "$WORK/dump.py" "$(cat "$D/nextgen.addr")" "$TOWNER" - "$WORK/live.dump" || die "reading the carried store through the API"
	python3 -I "$WORK/compare.py" "$WORK/old.dump" "$WORK/live.dump" declared >"$WORK/live.out"
	grep '^ADDED' "$WORK/live.out" | sed 's/^/    /'
	grep -v '^ADDED\|^compared' "$WORK/live.out" | head -20 | sed 's/^/    /'
	check "F.2 every declared object and secret description read now is the same as under release $RF but for the added fields above, the controllers' declarations aside (F.3) ($(tail -1 "$WORK/live.out"))" grep -q 'differing 0$' "$WORK/live.out"
	# F.5 (the raise) No instance is started again.
	nx list instance --tenant a
	check "F.5 the instances in a are the same after the raise, none started again ($(say "$I0" | grep -c .) lines)" [ "$OUT" = "$I0" ]
	python3 -I "$WORK/inst.py" "$A/instances.json" >"$WORK/inst.raised"
	check "F.5 the fake node's running instances keep their identities, generations and start times through the raise ($(grep -c . "$WORK/inst.raised"): $(cut -d' ' -f1 "$WORK/inst.raised" | tr '\n' ' '))" cmp -s "$WORK/inst.old" "$WORK/inst.raised"
	check "F.5 the fake node of release $RF stayed up and reconnected" kill -0 "$NPID"

	# F.3 The controllers and their declarations are a fresh store's.
	nx controllers
	say "$OUT" | sed 's/declaration revision [0-9.]*/declaration revision -/' >"$WORK/ctl.carried"
	nx controllers --order
	say "$OUT" >"$WORK/order.carried"
	CPID=$PID D_CARRIED=$D D=$D7
	mkdir -p "$D"
	start_server "$NEW"
	ok=$?
	FPID=$PID PID=$CPID
	[ "$ok" = 0 ] || die "release $RT did not start on a fresh store: $(tail -3 "$D.err")"
	nx controllers
	say "$OUT" | sed 's/declaration revision [0-9.]*/declaration revision -/' >"$WORK/ctl.fresh"
	nx controllers --order
	say "$OUT" >"$WORK/order.fresh"
	python3 -I "$WORK/dump.py" "$(cat "$D/nextgen.addr")" "$TOWNER" - "$WORK/fresh.dump" || die "reading the fresh store through the API"
	kill -TERM "$FPID" 2>/dev/null; wait "$FPID" 2>/dev/null; FPID=""
	rm -rf "$D" "$D.out" "$D.err" "$D.lock" "$D.secrets.key"
	D=$D_CARRIED
	check "F.3 controllers --order is a fresh release $RT store's ($(grep -c . "$WORK/order.fresh"): $(sed 's/^controller://' "$WORK/order.fresh" | tr '\n' ' '))" cmp -s "$WORK/order.carried" "$WORK/order.fresh"
	diff "$WORK/ctl.fresh" "$WORK/ctl.carried" | head -10 | sed 's/^/    /'
	check "F.3 controllers prints what it prints on a fresh release $RT store, each declaration's revision aside ($(grep -c . "$WORK/ctl.fresh") lines)" cmp -s "$WORK/ctl.carried" "$WORK/ctl.fresh"
	python3 -I "$WORK/decls.py" "$WORK/fresh.dump" "$WORK/live.dump" >"$WORK/decls.out"
	grep -v '^compared' "$WORK/decls.out" | head -10 | sed 's/^/    /'
	check "F.3 each controller's declaration holds the same fields, byte for byte, as on a fresh release $RT store ($(tail -1 "$WORK/decls.out"))" grep -q 'differing 0$' "$WORK/decls.out"

	# F.4 The controllers this release brings act on the carried store.
	if grep -qx 'controller:sign-in' "$WORK/order.carried" && grep -qx 'controller:backups' "$WORK/order.carried" && grep -q '^object root kind backup_target	' "$WORK/fresh.dump"; then
		apply signin root '{"changes": [{"op": "put", "kind": "gateway", "name": "si", "fields": {"node": "'$NODE'", "address": "192.0.2.11", "sign_in_host": "sign-in.cf.example.com"}}]}' || die "release $RT refused a gateway with a sign-in host on the carried store"
		KEY=0
		for i in $(seq 100); do
			nx secret list --tenant root
			KEY=$(say "$OUT" | grep -c '^secret root/sign-in-key .*writer: controller:sign-in')
			[ "$KEY" = 1 ] && break
			sleep 0.1
		done
		say "$OUT" | grep '^secret root/sign-in-key' | sed 's/^/    /' | cut -c1-160
		check "F.4 controller:sign-in acts on gateway si's sign-in host: it makes the sign-in key root/sign-in-key within 10 s" [ "$KEY" = 1 ]
		umask 077
		printf 'nextgen' >"$WORK/cred.user"
		printf 'not-a-real-password' >"$WORK/cred.pass"
		nx secret set backup-target "username=@$WORK/cred.user" "password=@$WORK/cred.pass" --tenant root
		rm -f "$WORK/cred.user" "$WORK/cred.pass"
		apply target root '{"changes": [{"op": "put", "kind": "backup_target", "name": "default", "fields": {"address": "https://backup.example.com/nextgen", "credential": "backup-target"}}]}' || die "release $RT refused a backup target on the carried store"
		nx get volume data --tenant a --field id
		VID=$OUT ORDER=""
		for i in $(seq 100); do
			nx decisions --from 1.0 --target "$VID"
			ORDER=$(say "$OUT" | grep -F 'controller:backups' | grep -F ' orders run ' | head -1)
			[ -n "$ORDER" ] && break
			sleep 0.1
		done
		say "    $ORDER" | cut -c1-160
		check "F.4 controller:backups orders a run of volume a/data, which release $RF made, within 10 s of the target" [ -n "$ORDER" ]
		# The node of release $RF speaks a protocol below the one that carries an order, so this
		# release's fake node takes over its directory, as a node's agent is raised after the
		# control plane.
		kill -TERM "$NPID" 2>/dev/null; wait "$NPID" 2>/dev/null
		NEXTGEN_TOKEN="$(cat "$WORK/token.node")" "$NEW" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$NODE" --dir "$A" \
			--script "web=listen:8080,filed=listen:8080,done=exit:0,held=listen:8080,api=listen:8080" >>"$WORK/fake.log" 2>&1 &
		NPID=$!
		for i in $(seq 200); do grep -qF 'backup a/data run ' "$A/orders" 2>/dev/null && break; sleep 0.1; done
		grep -F 'backup a/data run ' "$A/orders" 2>/dev/null | head -1 | cut -c1-110 | sed 's/^/    the fake node noted: /'
		check "F.4 the fake node of release $RT, on the same directory, is sent that order" grep -qF 'backup a/data run ' "$A/orders"
		python3 -I "$WORK/inst.py" "$A/instances.json" >"$WORK/inst.swapped"
		check "F.5 the fake node of release $RT adopts the same instances, with the same identities, generations and start times" cmp -s "$WORK/inst.old" "$WORK/inst.swapped"
		nx status --field undeclared_reads
		check "F.4 no controller read anything its declaration does not name (undeclared_reads $OUT)" [ "$OUT" = 0 ]
	else
		say "    F.4 not run: release $RT does not have both controller:sign-in and controller:backups, or has no backup_target kind"
	fi
	nx list instance --tenant a
	check "F.5 the instances in a are still the same, none started again" [ "$OUT" = "$I0" ]

	# F.6 The release that made the store refuses it now.
	kill -TERM "$NPID" 2>/dev/null; wait "$NPID" 2>/dev/null; NPID=""
	stop_server
	E2=$(entries)
	if start_server "$OLD"; then
		bad "F.6 release $RF serves the carried store"
		stop_server
	else
		pass "F.6 release $RF refuses the carried store: $(tail -1 "$D.err" | cut -c1-200)"
	fi
	check "F.6 and writes no store entry to it" [ "$(entries)" = "$E2" ]

	# F.7 A store this release cannot bring forward. Under the old release, a person adds a field
	# of type string to a root kind, named as a field the new release adds to that kind (the
	# first such the old release lets a person add, from the ADDED lines of F.2). The new
	# release would give the field another type: it refuses the store by name, and nothing is
	# written.
	D_CARRIED=$D D=$D7 CLI=$OLD TAKEN=""
	mkdir -p "$D"
	start_server "$OLD" || die "release $RF did not start on a fresh store: $(tail -3 "$D.err")"
	for kf in $(sed -n 's/^ADDED \([a-z_]*\) field \([a-z0-9_-]*\) (id .*/\1:\2/p' "$WORK/live.out" | head -8); do
		kindput "${kf%%:*}" "${kf#*:}" >"$WORK/taken.json"
		nx plan -f "$WORK/taken.json" --tenant root
		[ "$CODE" = 0 ] || continue
		nx apply -f "$WORK/taken.json" --tenant root
		[ "$CODE" = 0 ] || die "release $RF planned a field ${kf#*:} on kind ${kf%%:*} and then refused its apply: $OUT"
		TAKEN=$kf
		break
	done
	stop_server
	if [ -n "$TAKEN" ]; then
		say "    under release $RF, a person added a string field ${TAKEN#*:} to kind ${TAKEN%%:*} in a second store"
		E7=$(entries)
		release_plan "$D" "$WORK/plan7.out" F.7
		P7CODE=$PCODE
		n7=$(wc -l <"$D.out") e7=$(wc -l <"$D.err")
		WHY7=""
		if start_server "$NEW"; then
			bad "F.7 release $RT serves a store whose kind ${TAKEN%%:*} holds a person's field ${TAKEN#*:}"
			stop_server
		else
			WHY7=$({ tail -n +$((n7 + 1)) "$D.out"; tail -n +$((e7 + 1)) "$D.err"; } | grep -o 'error\[[A-Z0-9]*\].*' | head -3)
			say "$WHY7" | sed 's/^/      /' | cut -c1-200
		fi
		check "F.7 release $RT refuses a store whose kind ${TAKEN%%:*} holds a person's field ${TAKEN#*:}, by name: $(say "$WHY7" | grep -o 'error\[[A-Z0-9]*\]' | sort -u | tr '\n' ' ')" grep -qF " ${TAKEN#*:} (field " <<<"$WHY7"
		said_by_server "$n7" "$e7" >"$WORK/said7.server"
		said_by_plan "$WORK/plan7.out" >"$WORK/said7.plan"
		diff "$WORK/said7.plan" "$WORK/said7.server" | head -10 | sed 's/^/    /'
		check "F.7 release-plan on a copy, before, exited 2 (got $P7CODE) with $(grep -o 'error\[P0508\]' "$WORK/plan7.out" | head -1) and the $(grep -c . "$WORK/said7.server") lines the server then refused the store with, line for line" \
			[ "$P7CODE" = 2 -a "$(grep -c 'error\[P0508\]' "$WORK/plan7.out")" -ge 1 -a -s "$WORK/said7.server" -a "$(cmp -s "$WORK/said7.plan" "$WORK/said7.server" && echo same)" = same ]
		check "F.7 and writes nothing: its $(say "$E7" | grep -c .) store entries are unchanged, byte for byte, and no finalize entry is written" \
			[ "$(entries)" = "$E7" -a "$("$NEW" log read --dir "$D" --from 1 | grep -c '"type":"finalize"')" = 0 ]
		if start_server "$OLD"; then
			pass "F.7 release $RF still opens it"
			stop_server
		else
			bad "F.7 release $RF no longer opens it: $(tail -1 "$D.err" | cut -c1-200)"
		fi
	else
		say "    F.7 not run: release $RF lets a person add none of the fields release $RT adds"
	fi
	D=$D_CARRIED
fi

# F.8 (--also-from COMMIT) A store of a release older still, carried straight to this one: the
# whole run again, on COMMIT's binary and this run's new one, in a work folder of its own.
if [ -n "$ALSO" ]; then
	if [ "$OUTCOME" != CARRIED ] || [ "$FAILS" != 0 ]; then
		bad "F.8 not run: the store of release $RF was not carried with every check holding"
	else
		TOP=$(git -C "$ROOT" rev-parse --show-toplevel) || die "--also-from: not in a git repository"
		ALSO=$(git -C "$TOP" rev-parse --verify "$ALSO^{commit}") || die "--also-from: no commit $ALSO"
		RA=$(git -C "$TOP" show "$ALSO:experiments/first-build/internal/release/release.go" 2>/dev/null | release_in)
		[ -n "$RA" ] && [ "$RA" -lt "$RF" ] || die "--also-from: commit ${ALSO:0:12} is release ${RA:-unknown}, not below release $RF"
		mkdir -p "$WORK/alsosrc"
		git -C "$TOP" archive "$ALSO" experiments/first-build | tar -x -C "$WORK/alsosrc" || die "git archive $ALSO"
		(cd "$WORK/alsosrc/experiments/first-build" && nice -n 19 go build -p 2 -o "$WORK/nextgen-also" ./cmd/nextgen) || die "building release $RA's binary"
		rm -rf "$WORK/alsosrc"
		say "== F.8 a store of release $RA (commit ${ALSO:0:12}), carried straight to release $RT"
		OLD_BIN=$WORK/nextgen-also OLD_RELEASE=$RA NEW_BIN=$NEW NEW_RELEASE=$RT bash "$ROOT/scripts/carry-forward.sh" --expect carried >"$WORK/also.log" 2>&1
		ACODE=$?
		grep -E '^(CARRIED|REFUSED|PASS F|FAIL)' "$WORK/also.log" | sed 's/^/    /' | cut -c1-200
		grep -F 'work directory kept' "$WORK/also.log" | sed 's/^/    /'
		check "F.8 a store of release $RA is carried straight to release $RT, in one finalize entry, every check of its run holding ($(grep -c '^PASS F' "$WORK/also.log") passed: $(tail -1 "$WORK/also.log" | cut -c1-100))" [ "$ACODE" = 0 ]
	fi
fi

say ""
if [ "$FAILS" = 0 ]; then
	say "PASS carry-forward: $OUTCOME, release $RT on a store of release $RF, in $(($(date +%s) - T0)) s"
else
	say "FAIL carry-forward: $OUTCOME with $FAILS failed checks, in $(($(date +%s) - T0)) s"
	exit 1
fi
