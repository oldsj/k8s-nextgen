#!/usr/bin/env bash
# groups13-store.sh: the independent check's attacks on the release 8 store carried forward
# by release 9, and on plan and admission of a route's groups (plans/home-cluster.md, "Build
# log: 1.3"). Fake nodes, on this machine.
#
#   R9=/path/to/this-release R8=/path/to/a-release-8-nextgen bash groups13-store.sh
#   PROV=/path/to/a-nextgen ...   the binary that runs the test provider (default R9): one
#                                 built with the scope groups taken out of the provider's
#                                 description shows plan's warning
#
# It prints what happened at each step, with "ok" or "BAD" where a step has one right answer,
# and exits 1 when any line is BAD. It writes only under its own temporary folder (kept with
# KEEP=1).
set -u
R9=${R9:?R9 is this release\'s nextgen} R8=${R8:?R8 is a release 8 nextgen}
PP=${G13_PORT:-19743}
ISSUER=https://127.0.0.1:$PP
ZONE=s13.example.com NODE=fake-a
WORK=$(mktemp -d "${TMPDIR:-/tmp}/g13s.XXXXXX")
D=$WORK/main A=$WORK/agent TOK=$WORK/tokens
PID="" NPID="" PVPID="" OKN=0 BADN=0 OUT="" CODE=0 CLI=$R8
say() { printf '%s\n' "$*"; }
ok() { OKN=$((OKN + 1)); say "ok  $*"; }
bad() { BADN=$((BADN + 1)); say "BAD $*"; }
chk() {
	local d=$1
	shift
	if eval "$*" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi
}
cleanup() {
	for p in $NPID $PID $PVPID; do kill -TERM "$p" 2>/dev/null; done
	sleep 0.5
	for p in $NPID $PID $PVPID; do kill -9 "$p" 2>/dev/null; done
	pkill -9 -f "server --dir $D " 2>/dev/null
	wait 2>/dev/null
	[ "${KEEP:-}" = 1 ] && say "kept $WORK" || rm -rf "$WORK"
}
trap cleanup EXIT
T="" # the token client commands use
nx() { OUT=$(NEXTGEN_TOKEN=$T "$CLI" "$@" --dir "$D" 2>&1); CODE=$?; }
show() { say "$OUT" | sed 's/^/    /' | cut -c1-420; }
start_server() { # start_server BINARY
	rm -f "$D/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 NEXTGEN_SIGNIN_ALLOW_LOOPBACK=1 NEXTGEN_SIGNIN_REFRESH=3s "$1" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >>"$D.out" 2>>"$D.err" &
	PID=$!
	local i=0
	until [ -f "$D/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || { say "server exited while starting: $(tail -3 "$D.err")"; return 1; }
		i=$((i + 1))
		[ $i -gt 300 ] && { say "server not ready"; return 1; }
		sleep 0.1
	done
}
stop_server() { kill -TERM "$PID" 2>/dev/null; wait "$PID" 2>/dev/null; PID=""; }
fake_up() { # fake_up BINARY LOG [FLAGS]
	local b=$1 log=$2
	shift 2
	"$b" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$NODE" --token "$(cat "$WORK/token.node")" --dir "$A" \
		--script "web=listen:8080,other=listen:8080,old=listen:8080,filed=listen:8080" "$@" >>"$log" 2>&1 &
	NPID=$!
}
fake_down() { kill -TERM "$NPID" 2>/dev/null; wait "$NPID" 2>/dev/null; NPID=""; }
waitlog() { # waitlog SECS FILE TEXT
	local end=$((SECONDS + $1))
	until grep -qF -- "$3" "$2" 2>/dev/null; do
		[ "$SECONDS" -ge "$end" ] && { say "    (\"$3\" not in $(basename "$2") after $1 s)"; return 1; }
		sleep 0.2
	done
}
cat >"$WORK/cs.py" <<'PY'
import json, sys
cmd, a = sys.argv[1], sys.argv[2:]
def out(c): print(json.dumps({"changes": c}))
def route(name, host, to, who, groups=None, gw="home"):
    f = {"host": host, "to": to, "port": 8080, "gateway": gw}
    if who != "-": f["who"] = who
    if groups is not None: f["groups"] = groups
    return {"op": "put", "kind": "route", "name": name, "fields": f}
def w(n, files=None):
    f = {"image": "docker.io/library/busybox:1.37", "ports": [{"port": 8080}]}
    if files: f["files"] = files
    return {"op": "put", "kind": "workload", "name": n, "fields": f}
if cmd == "tenant":
    out([{"op": "put", "kind": "tenant", "name": a[0], "fields": {"description": "groups13 check"}}])
elif cmd == "edge":
    node, addr, zone = a
    out([{"op": "put", "kind": "domain", "name": "s13", "fields": {"domain": zone, "dns": "rfc2136", "credential": "tsig",
          "dns_server": "127.0.0.1:1", "dns_key_name": "k", "directory": "https://127.0.0.1:1/directory"}},
         {"op": "put", "kind": "gateway", "name": "home", "fields": {"node": node, "address": addr, "sign_in_host": "sign-in." + zone}}])
elif cmd == "idp":
    out([{"op": "put", "kind": "identity_provider", "name": "home", "fields": {"issuer": a[0], "client_id": "nextgen-test", "client_secret": "oidc", "ca": open(a[1]).read()}}])
elif cmd == "apps":
    z = a[0]
    out([w("web"), w("other"), w("old"), w("filed", [{"path": "/etc/app/conf", "text": "key = value\n", "mode": "0440"}]),
         route("old", "old." + z, "old", "signed-in"), route("pubr", "pub." + z, "other", "public"), route("filed", "filed." + z, "filed", "signed-in")])
elif cmd == "route":  # route NAME ZONE TO WHO [GROUPS-JSON]
    out([route(a[0], a[0] + "." + a[1], a[2], a[3], json.loads(a[4]) if len(a) > 4 else None)])
PY
py() { python3 -I "$WORK/cs.py" "$@"; }
plan_apply() { # plan_apply LABEL WANT(refused CODE | accepted) FILE TENANT
	local l=$1 want=$2 f=$3 t=$4 p a
	nx plan -f "$f" --tenant "$t"
	p="$CODE:$(say "$OUT" | grep -o 'error\[[A-Z0-9]*\] [^:]*' | head -3 | tr '\n' ';')"
	nx apply -f "$f" --tenant "$t"
	a="$CODE:$(say "$OUT" | grep -o 'error\[[A-Z0-9]*\] [^:]*' | head -3 | tr '\n' ';')"
	if [ "$want" = accepted ]; then
		case "$p $a" in "0: 0:") ok "$l: accepted by plan and by apply" ;; *) bad "$l: plan $p apply $a, want accepted" ;; esac
	else
		case "$p" in 2:*"$want"*) case "$a" in 0:*) bad "$l: plan $p but apply $a" ;; *"$want"*) ok "$l: refused by plan ($p) and by apply ($a)" ;; *) bad "$l: plan $p apply $a" ;; esac ;; *) bad "$l: plan $p apply $a, want $want" ;; esac
	fi
}
# objs FILE: every declared object, the secrets' descriptions and the instances, as the API
# gives them to the admin token, one after another.
objs() {
	local t k n a
	a=$(cat "$D/nextgen.addr")
	for x in root:domain:s13 root:gateway:home root:identity_provider:home root:tenant:team root:tenant:other-team \
		team:workload:web team:workload:other team:workload:old team:workload:filed team:route:old team:route:pubr team:route:filed; do
		t=${x%%:*} n=${x##*:} k=${x#*:} k=${k%%:*}
		[ "$t" = root ] || t=root/$t
		printf '%s ' "$x"
		curl -sS --max-time 10 -H "Authorization: Bearer $TOWNER" "http://$a/v1/object?tenant=$t&kind=$k&name=$n"
		echo
	done >"$1"
	for x in root:tsig root:oidc team:appsecret; do
		printf '%s ' "$x"
		curl -sS --max-time 10 -H "Authorization: Bearer $TOWNER" "http://$a/v1/secret/show?tenant=$([ "${x%%:*}" = root ] || printf root/)${x%%:*}&name=${x##*:}"
		echo
	done >>"$1"
	for k in instance placement outcome; do
		printf '%s ' "$k"
		curl -sS --max-time 10 -H "Authorization: Bearer $TOWNER" "http://$a/v1/objects?tenant=root/team&kind=$k"
		echo
	done >"$1.run"
}
dump() { # dump DIR-OUT: each kind's revisions and live counts as the store holds them, the server stopped
	mkdir -p "$1"
	for k in tenant workload route gateway domain identity_provider secret volume placement instance certificate node; do
		"$R9" debug store --dir "$D" --kind $k >"$1/$k" 2>"$1/$k.err"
	done
}

# ---- 4. a release 8 store with content ---------------------------------------------------
say "== 4 a release 8 store, carried forward"
T=$("$R8" token add --file "$TOK" --person owner --role admin | tail -1)
TOWNER=$T
"$R8" token add --file "$TOK" --node "$NODE" | tail -1 >"$WORK/token.node"
TB=$("$R8" token add --file "$TOK" --person tb --role admin --tenant other-team | tail -1)
mkdir -p "$D" "$A"
printf 'g13-store-secret' >"$WORK/client-secret"
"${PROV:-$R9}" debug oidc-provider --listen "127.0.0.1:$PP" --issuer "$ISSUER" --client-id nextgen-test --client-secret-file "$WORK/client-secret" \
	--redirect-uri "https://sign-in.$ZONE/.nextgen/sign-in/callback" --ca-out "$WORK/provider-root.pem" >"$WORK/provider.log" 2>&1 &
PVPID=$!
for i in $(seq 50); do [ -s "$WORK/provider-root.pem" ] && break; sleep 0.1; done
start_server "$R8" || exit 2
for t in team other-team; do py tenant $t >"$WORK/t.json"; nx apply -f "$WORK/t.json" --tenant root; done
printf 'bm90LWEtcmVhbC10c2lnLWtleQ==' >"$WORK/tsig"
nx secret set tsig --tenant root <"$WORK/tsig"
py edge $NODE 192.0.2.10 $ZONE >"$WORK/edge.json"; nx apply -f "$WORK/edge.json" --tenant root
nx secret set oidc --tenant root <"$WORK/client-secret"
py idp "$ISSUER" "$WORK/provider-root.pem" >"$WORK/idp.json"; nx apply -f "$WORK/idp.json" --tenant root
printf 'app-secret-value' >"$WORK/as"; nx secret set appsecret --tenant team <"$WORK/as"
py apps $ZONE >"$WORK/apps.json"; nx apply -f "$WORK/apps.json" --tenant team
[ "$CODE" = 0 ] || { say "release 8 refused the content: $OUT"; exit 2; }
# a route with who left out (the seed's default, members), to see what release 8 holds
py route mem $ZONE web - >"$WORK/mem.json"; nx apply -f "$WORK/mem.json" --tenant team
say "    release 8, a route with who left out: exit $CODE $(say "$OUT" | grep -o 'error\[[A-Z0-9]*\][^;]*' | head -1 | cut -c1-200)"
fake_up "$R8" "$WORK/fake.r8.log"
waitlog 30 "$WORK/fake.r8.log" "route team/old old.$ZONE"
sleep 3
nx status --field cluster_version; V8=$OUT
objs "$WORK/objs8"
RID=$(grep '^team:route:old ' "$WORK/objs8" | grep -o '"id":"[^"]*"' | head -1 | cut -d'"' -f4)
say "    route old's identity: ${RID:-not found}; objects read through the API: $(grep -c '"id"' "$WORK/objs8") of $(grep -c . "$WORK/objs8")"
nx history --id "$RID"; H8=$OUT
nx list instance --tenant team; I8=$OUT
stop_server
nx_last() { "$R9" log verify --dir "$D" 2>&1 | tail -1; }
L8=$(nx_last)
say "    release 8 store: cluster version $V8; log: $L8"
dump "$WORK/d8"
cp -R "$D" "$WORK/main.r8copy"
# two starts at once on a copy of the release 8 store: one finalize, one server
C=$WORK/main.r8copy
for i in 1 2; do
	NEXTGEN_TEST_HOOKS=1 NEXTGEN_SIGNIN_ALLOW_LOOPBACK=1 "$R9" server --dir "$C" --tokens "$TOK" --secret-key "$D.secrets.key" >"$C.$i.out" 2>"$C.$i.err" &
	eval "CP$i=$!"
done
sleep 4
alive=0
for p in $CP1 $CP2; do kill -0 $p 2>/dev/null && alive=$((alive + 1)); done
chk "two release 9 servers started at once on a copy of the release 8 store: one runs ($alive), one finalize is written ($(cat "$C".?.out | grep -c 'finalize written')), the other says: $(cat "$C".?.err | grep -i 'in use' | head -1 | sed "s#$WORK#WORK#g" | cut -c1-160)" '[ "$alive" = 1 ] && [ "$(cat "$C".?.out | grep -c "finalize written")" = 1 ]'
kill -TERM $CP1 $CP2 2>/dev/null
wait $CP1 $CP2 2>/dev/null
say "    the copy's log after: $("$R9" log verify --dir "$C" 2>&1 | tail -1 | cut -c1-60)"

# interrupt the finalize: kill the release 9 server just after it starts, several times
for d in 0.02 0.05 0.1 0.2 0.35 0.5; do
	NEXTGEN_TEST_HOOKS=1 NEXTGEN_SIGNIN_ALLOW_LOOPBACK=1 "$R9" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >>"$D.kill.out" 2>>"$D.kill.err" &
	kp=$!
	sleep $d
	kill -9 $kp 2>/dev/null
	wait $kp 2>/dev/null
done
say "    after six kills (20 to 500 ms after start): finalize lines so far: $(grep -c 'finalize written' "$D.kill.out"); log: $(nx_last)"
# two starts at once
rm -f "$D/nextgen.addr"
NEXTGEN_TEST_HOOKS=1 NEXTGEN_SIGNIN_ALLOW_LOOPBACK=1 NEXTGEN_SIGNIN_REFRESH=3s "$R9" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >>"$D.out" 2>>"$D.err" &
PID=$!
NEXTGEN_TEST_HOOKS=1 NEXTGEN_SIGNIN_ALLOW_LOOPBACK=1 "$R9" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >"$D.second.out" 2>"$D.second.err" &
P2=$!
sleep 4
if kill -0 $PID 2>/dev/null && kill -0 $P2 2>/dev/null; then bad "two release 9 servers run on one store at once"; kill -9 $P2; else
	ok "of two starts at once, one runs: the other said: $(tail -1 "$D.second.err" "$D.err" 2>/dev/null | grep -v '^==>' | grep -i 'lock\|held\|another\|in use' | head -1 | cut -c1-200)"
fi
kill -0 $PID 2>/dev/null || { PID=$P2; }
for i in $(seq 100); do [ -f "$D/nextgen.addr" ] && break; sleep 0.1; done
CLI=$R9
say "    the server(s) printed about the raise:"
cat "$D.kill.out" "$D.out" "$D.second.out" 2>/dev/null | sed -n '/brings this store/,/finalize written/p' | sed 's/^/      /'
chk "exactly one finalize was written, across the kills and the two starts" '[ "$(cat "$D.kill.out" "$D.out" "$D.second.out" | grep -c "finalize written")" = 1 ]'
nx status --field cluster_version; chk "cluster version 9 (got $OUT)" '[ "$OUT" = 9 ]'
nx status --field failed_entries; chk "no failed entry (got $OUT)" '[ "$OUT" = 0 ]'
# the release 8 fake node, still running, reconnects at protocol 12
sleep 6
nx node $NODE --field session; say "    the node's session after the raise: $(say "$OUT" | head -2 | tr '\n' ' ' | cut -c1-200)"
objs "$WORK/objs9"
# an object reads back equal when its JSON is the same but for a route's new field
python3 -I - "$WORK/objs8" "$WORK/objs9" <<'PYEQ' >"$WORK/objs.diff"
import json, sys
a, b = [dict(l.split(" ", 1) for l in open(f) if " " in l) for f in sys.argv[1:3]]
n = 0
for k in a:
    x, y = json.loads(a[k]), json.loads(b.get(k, "null"))
    def strip(o):
        if isinstance(o, dict):
            return {kk: strip(v) for kk, v in o.items() if not (kk == "kind_rev" and o.get("kind") == "route")}
        if isinstance(o, list):  # a route's new field, with its default, and its kind's new revision
            return [strip(v) for v in o if not (isinstance(v, dict) and v.get("name") == "groups" and v.get("id") == 8 and v.get("value") == [])]
        return o
    if strip(x) != strip(y):
        n += 1
        print("DIFFERS", k, json.dumps(x)[:300], "=>", json.dumps(y)[:300])
print("compared", len(a), "differing", n)
PYEQ
tail -1 "$WORK/objs.diff" | sed 's/^/    declared objects and secret descriptions, before and after: /'
grep DIFFERS "$WORK/objs.diff" | cut -c1-700 | sed 's/^/      /'
chk "every declared object and secret description reads back equal, but for a route's new field (groups, field 8, []) and its kind's revision" 'grep -q "differing 0" "$WORK/objs.diff" && [ "$(grep -c . "$WORK/objs8")" -ge 15 ]'
say "    a route after the raise: $(grep '^team:route:old ' "$WORK/objs9" | cut -c1-420)"
if cmp -s "$WORK/objs8.run" "$WORK/objs9.run"; then say "    instances, placements and outcomes: the same bytes before and after"; else
	say "    instances, placements and outcomes differ:"; diff <(tr ',' '\n' <"$WORK/objs8.run") <(tr ',' '\n' <"$WORK/objs9.run") | grep '^[<>]' | head -12 | cut -c1-200 | sed 's/^/      /'; fi
nx list instance --tenant team; chk "the instances listed are the same before and after ($(say "$I8" | grep -c .) lines)" '[ -n "$I8" ] && [ "$OUT" = "$I8" ]'
nx decisions --from 1.0 --tenant team; say "    generations named by decisions so far: $(say "$OUT" | grep -o 'generation [0-9]*' | sort | uniq -c | tr '\n' ';')"
chk "no decision names a generation above 1 (no instance was started again)" '! say "$OUT" | grep -q "generation [2-9]"'
nx history --id "$RID"; H9=$OUT
chk "history of route old still reads its release 8 entries ($(say "$H8" | grep -c .) lines then, $(say "$H9" | grep -c .) now)" '[ -n "$RID" ] && [ -n "$H8" ] && [ "$(say "$H8" | head -3)" = "$(say "$H9" | head -3)" ]'
say "    history of route old now: $(say "$H9" | tr '\n' '|' | cut -c1-400)"
nx get route old --tenant team --field groups; chk "route old reads groups [] (got $OUT)" '[ "$OUT" = "[]" ]'
# the agent replaced: the fake node of this release, on the same folder
fake_down
fake_up "$R9" "$WORK/fake.r9.log"
waitlog 30 "$WORK/fake.r9.log" "route team/old old.$ZONE"
sleep 3
nx list instance --tenant team; chk "after the agent is replaced by this release's, the instances listed are still the same" '[ "$OUT" = "$I8" ]'
say "    the new fake node's start lines: $(grep -c 'start\|started' "$WORK/fake.r9.log")"
grep -n 'start' "$WORK/fake.r9.log" | head -4 | sed 's/^/      /' | cut -c1-220

# ---- 5. plan and admission ---------------------------------------------------------------
say "== 5 plan and admission"
G='["GRPfam-9c1"]'
py route web $ZONE web public "$G" >"$WORK/c.json"; plan_apply "groups on a public route" P0524 "$WORK/c.json" team
py route web $ZONE web members "$G" >"$WORK/c.json"; plan_apply "groups on a members route" P0524 "$WORK/c.json" team
py route web $ZONE web - "$G" >"$WORK/c.json"; plan_apply "groups on a route with who left out (the default)" P0524 "$WORK/c.json" team
py route web $ZONE web signed-in '[""]' >"$WORK/c.json"; plan_apply "an empty group name" P0104 "$WORK/c.json" team
py route web $ZONE web signed-in '["a\u0000b"]' >"$WORK/c.json"; plan_apply "a NUL in a group name" P0104 "$WORK/c.json" team
py route web $ZONE web signed-in '["ok", 5]' >"$WORK/c.json"; plan_apply "a number in the list" P0 "$WORK/c.json" team
py route web $ZONE web signed-in '"GRPfam-9c1"' >"$WORK/c.json"; plan_apply "groups as one string" P0 "$WORK/c.json" team
py route web $ZONE web signed-in 'null' >"$WORK/cn.json"
python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); d["changes"][0]["fields"]["groups"]=None; print(json.dumps(d))' "$WORK/cn.json" >"$WORK/c.json"
nx plan -f "$WORK/c.json" --tenant team; say "    groups: null at plan: exit $CODE $(say "$OUT" | grep -o 'error\[[A-Z0-9]*\][^;]*' | head -1 | cut -c1-160)"
# names that look alike: a zero-width space inside, a no-break space at the end, a decomposed letter
py route web3 $ZONE other signed-in '["fam\u200bily", "admins\u00a0", "cafe\u0301"]' >"$WORK/c.json"; nx plan -f "$WORK/c.json" --tenant team
say "    plan of names with a zero-width space, a no-break space at the end, and a decomposed letter: exit $CODE"
say "$OUT" | grep -E 'who:|error' | cut -c1-330 | sed 's/^/      /' | cat -v | head -3
py route web $ZONE web signed-in "$G" >"$WORK/web.json"; plan_apply "a signed-in route with one group" accepted "$WORK/web.json" team
nx plan -f "$WORK/web.json" --tenant team
# signed-in to public with the groups left, in one changeset
py route web $ZONE web public "$G" >"$WORK/c.json"; plan_apply "who changed to public with the groups left, in one changeset" P0524 "$WORK/c.json" team
# signed-in with groups to public with groups not mentioned: what the store then holds
py route web $ZONE web public >"$WORK/c.json"; nx apply -f "$WORK/c.json" --tenant team
nx get route web --tenant team --field groups; say "    who changed to public with groups not mentioned: apply exit $CODE; the route now holds groups $OUT"
chk "a put that leaves groups out clears them (a put is the whole object)" '[ "$OUT" = "[]" ]'
py route web $ZONE web signed-in "$G" >"$WORK/c.json"; plan_apply "public to signed-in with groups added, in one changeset" accepted "$WORK/c.json" team
# other write paths
T=$TOWNER
CLI=$R8
nx apply -f "$WORK/web.json" --tenant team; say "    the release 8 command line applying a route with groups to this server: exit $CODE $(say "$OUT" | tail -1 | cut -c1-200)"
py route web $ZONE web signed-in '[""]' >"$WORK/c.json"; nx apply -f "$WORK/c.json" --tenant team
chk "the release 8 command line cannot put an empty group name ($(say "$OUT" | grep -o 'error\[[A-Z0-9]*\]' | head -1))" '[ "$CODE" != 0 ]'
py route web $ZONE web public "$G" >"$WORK/c.json"; nx apply -f "$WORK/c.json" --tenant team
chk "nor groups on a public route ($(say "$OUT" | grep -o 'error\[[A-Z0-9]*\]' | head -1))" '[ "$CODE" != 0 ]'
CLI=$R9
ADDR=$(cat "$D/nextgen.addr")
api() { curl -sS --max-time 10 -H "Authorization: Bearer $T" -H 'Content-Type: application/json' "$@"; }
for c in public-with-groups empty-name; do
	[ $c = empty-name ] && py route web $ZONE web signed-in '["", "x"]' >"$WORK/c.json"
	python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(json.dumps({"tenant":"root/team","changeset":d}))' "$WORK/c.json" >"$WORK/api.json"
	for path in apply approve; do
		r=$(api -X POST "http://$ADDR/v1/$path" --data-binary @"$WORK/api.json" | cut -c1-240)
		say "    direct POST /v1/$path, $c: $r"
	done
done
nx approve -f "$WORK/c.json" --tenant team; say "    approve of the empty name: exit $CODE $(say "$OUT" | grep -o 'error\[[A-Z0-9]*\][^;]*' | head -1 | cut -c1-120)"
nx get route web --tenant team --field groups; chk "after every refused write, route web still holds its one group" '[ "$OUT" = "$G" ] || [ "$OUT" = "[\"GRPfam-9c1\"]" ]'
say "    route web holds: $OUT"
# plan's words
nx plan -f "$WORK/web.json" --tenant team
py route web2 $ZONE other signed-in '["GRPfam-9c1","GRPadm-7e2"]' >"$WORK/c.json"; nx plan -f "$WORK/c.json" --tenant team
say "    plan of a new route with two groups:"; say "$OUT" | grep -iE 'who:|limits|scope|protocol|group' | sed 's/^/      /' | cut -c1-600
py route web $ZONE web signed-in >"$WORK/c.json"; nx plan -f "$WORK/c.json" --tenant team
say "    plan of route web with its groups removed:"; say "$OUT" | grep -iE 'who:|limits|scope|group|admit|~|\+|-' | sed 's/^/      /' | cut -c1-600
chk "plan of the removal says every signed-in person is admitted" 'say "$OUT" | grep -q "every signed-in person is admitted"'

# two gateways at one address, and one host on two routes: can the control plane make the
# snapshot that the gateway's "the one that admits fewer" rule is there for
python3 -I -c 'import json,sys; print(json.dumps({"changes":[{"op":"put","kind":"gateway","name":"second","fields":{"node":sys.argv[1],"address":"192.0.2.10"}}]}))' $NODE >"$WORK/c.json"
nx plan -f "$WORK/c.json" --tenant root; say "    a second gateway at the first one's address on the same node: plan exit $CODE $(say "$OUT" | grep -o 'error\[[A-Z0-9]*\][^;]*' | head -1 | cut -c1-200)"
G2=$CODE
[ "$G2" = 0 ] && nx apply -f "$WORK/c.json" --tenant root
python3 -I -c 'import json,sys; z=sys.argv[1]; print(json.dumps({"changes":[{"op":"put","kind":"workload","name":"w2","fields":{"image":"docker.io/library/busybox:1.37","ports":[{"port":8080}]}},{"op":"put","kind":"route","name":"dup","fields":{"host":"web."+z,"to":"w2","port":8080,"who":"public","gateway":sys.argv[2]}}]}))' $ZONE "$([ "$G2" = 0 ] && echo second || echo home)" >"$WORK/c.json"
nx plan -f "$WORK/c.json" --tenant other-team; say "    route web's host on a public route of another tenant: plan exit $CODE $(say "$OUT" | grep -o 'error\[[A-Z0-9]*\][^;]*' | head -2 | tr '\n' ' ' | cut -c1-300)"
chk "plan refuses a second route at route web's host, in another tenant" '[ "$CODE" != 0 ]'

# ---- 3. a release 8 fake node against this control plane ---------------------------------
say "== 3 a release 8 node (its fake node, protocol 12 at most) against this control plane"
fake_down
: >"$WORK/fake.r8b.log"
fake_up "$R8" "$WORK/fake.r8b.log"
waitlog 30 "$WORK/fake.r8b.log" "route team/old old.$ZONE"
sleep 2
chk "the release 8 node is not sent route web" '! grep -q "route team/web " "$WORK/fake.r8b.log"'
say "    routes it was sent: $(grep -o 'route team/[a-z0-9]* [^ ]*' "$WORK/fake.r8b.log" | sort -u | tr '\n' ';')"
nx node $NODE; say "$OUT" | grep -i 'not served' | sed 's/^/    /' | cut -c1-400
chk "the node's view has a not served line for route web" 'say "$OUT" | grep -q "not served.*team/web"'
chk "the node's view names no group" '! say "$OUT" | grep -q GRP'

# ---- 6. what is logged and shown ---------------------------------------------------------
say "== 6 what is logged and shown"
chk "the server's output and log name no group" '! grep -q GRP "$D.out" "$D.err"'
grep -n GRP "$D.out" "$D.err" | head -3 | cut -c1-300 | sed 's/^/    /'
grep -h 'is not sent to node' "$D.err" "$D.out" | tail -1 | cut -c1-400 | sed 's/^/    the server logged: /'
T=$TB
nx get route web --tenant team; say "    another tenant's token, get route web --tenant team: exit $CODE $(say "$OUT" | tail -1 | cut -c1-200)"
chk "another tenant's token cannot read the route or its groups" '[ "$CODE" != 0 ] && ! say "$OUT" | grep -q GRP'
nx list route --tenant team; chk "nor list the tenant's routes" '[ "$CODE" != 0 ] && ! say "$OUT" | grep -q GRP'
nx node $NODE; say "    another tenant's token, node view: exit $CODE $(say "$OUT" | grep -c 'team/') lines naming tenant team's objects"
chk "another tenant's token sees no group in the node view" '! say "$OUT" | grep -q GRP'
nx decisions --from 1.0 --tenant team; chk "nor in tenant team's decisions" '! say "$OUT" | grep -q GRP'
nx explain route web --tenant team; chk "nor in explain" '! say "$OUT" | grep -q GRP'
nx changesets --tenant team; chk "nor in tenant team's changesets" '! say "$OUT" | grep -q GRP'
T=$TOWNER
nx get route web --tenant team; chk "the tenant's own reader (here the admin) reads the route's groups" 'say "$OUT" | grep -q GRPfam-9c1'

# ---- 4b. a release 8 binary on the now release 9 store -----------------------------------
say "== 4b release 8 on the release 9 store"
fake_down
stop_server
L9=$(nx_last)
dump "$WORK/d9"
say "    log before the raise: $L8"
say "    log now:              $L9"
for k in tenant workload gateway domain identity_provider secret volume placement instance certificate node; do
	if cmp -s "$WORK/d8/$k" "$WORK/d9/$k"; then say "    kind $k: the same bytes before and after ($(wc -l <"$WORK/d9/$k" | tr -d ' ') lines)"; else say "    kind $k: differs: $(diff "$WORK/d8/$k" "$WORK/d9/$k" | head -4 | cut -c1-200 | tr '\n' '|')"; fi
done
say "    kind route: $(diff "$WORK/d8/route" "$WORK/d9/route" | grep -c '^[<>]') lines differ; a sample:"
diff "$WORK/d8/route" "$WORK/d9/route" | head -6 | cut -c1-260 | sed 's/^/      /'
"$R8" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >"$D.r8.out" 2>"$D.r8.err" &
p=$!
sleep 4
if kill -0 $p 2>/dev/null; then bad "release 8 serves the release 9 store"; kill -9 $p; else ok "release 8 refuses the release 9 store: $(tail -1 "$D.r8.err" | cut -c1-300)"; fi
wait $p 2>/dev/null
chk "and wrote nothing to it (log: $(nx_last))" '[ "$(nx_last)" = "$L9" ]'

say ""
say "$OKN ok, $BADN BAD"
[ "$BADN" = 0 ]
