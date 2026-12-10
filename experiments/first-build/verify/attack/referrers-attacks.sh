#!/bin/bash
# The command that lists what refers to an object (plans/referrers.md): the independent
# verifier's attacks. Each case prints HELD, BROKEN, NOT RUN or NOTE and one line of what it
# saw. It starts its own server and one fake node on a fresh store, on this machine only, on a
# port the server picks, and stops them at the end.
#
#   NEXTGEN=/path/to/nextgen [W=/empty/dir] bash verify/attack/referrers-attacks.sh
#   ONLY="scope- page-" ...   # only the cases whose names hold one of these words
#   BIG=20000 ...             # referrers of the cost case's object (default 20000)
#
# It needs bash 3.2, python3 (standard library only, run with -I, for raw HTTP, timing and
# JSON) and perl; no jq or curl. referrers-helper.py sits beside it.
#
# Cases, by the attack they belong to:
#   1 scope                    scope-same scope-time scope-root-secret
#   2 the counted-but-hidden   cross-child cross-rootonly cross-shadow
#   3 listed set vs refusal    set-model set-refusal set-get set-tombstone (get is read as the
#                              route GET /v1/object returns it: the command prints text)
#   4 paging edges             page-limit page-after page-gone page-churn page-move
#   5 cost                     cost-big cost-clients cost-decisions
#   6 output                   out-name out-pos out-json
#   7 restart                  restart
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
PYH="python3 -I $HERE/referrers-helper.py"
BIN=${NEXTGEN:?set NEXTGEN to a built nextgen}
case $BIN in /*) ;; *) BIN=$PWD/$BIN ;; esac
BIG=${BIG:-20000}
MADE=""
if [ -z "${W:-}" ]; then
	TMPROOT=${TMPDIR:-/tmp}
	W=$(mktemp -d "${TMPROOT%/}/referrers-attack.XXXXXX")
	MADE=1
fi
mkdir -p "$W/json" && cd "$W" || exit 2
W=$(pwd -P)
D=$W/store
PID=""
FPID=""
CPID=""
say() { printf '%s\n' "$*"; }
cleanup() {
	[ -n "$CPID" ] && kill "$CPID" 2>/dev/null && wait "$CPID" 2>/dev/null
	[ -n "$FPID" ] && kill -CONT "$FPID" 2>/dev/null && kill -TERM "$FPID" 2>/dev/null && wait "$FPID" 2>/dev/null
	[ -n "$PID" ] && kill -TERM "$PID" 2>/dev/null && wait "$PID" 2>/dev/null
	[ -n "$MADE" ] && rm -rf "$W"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP

held() { say "HELD    $1: $2"; }
broken() { say "BROKEN  $1: $2"; }
notrun() { say "NOT RUN $1: $2"; }
note() { say "NOTE    $1: $2"; }
wants() {
	[ -z "${ONLY:-}" ] && return 0
	local w
	for w in $ONLY; do case $1 in *"$w"*) return 0 ;; esac; done
	return 1
}
ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time*1000'; }

TOK=$("$BIN" token add --file "$W/tokens" --person owner --role admin | tail -1)
NODE=$("$BIN" token add --file "$W/tokens" --node fake-r | tail -1)
start() {
	local i=0
	rm -f "$D/nextgen.addr"
	"$BIN" server --dir "$D" --tokens "$W/tokens" --secret-key "$W/secrets.key" --time-scale 10 >>"$W/server.out" 2>>"$W/server.err" &
	PID=$!
	while [ ! -f "$D/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || { say "the server exited while starting: $(tail -3 "$W/server.err")"; exit 2; }
		i=$((i + 1))
		[ $i -gt 300 ] && { say "the server was not ready within 30 s"; exit 2; }
		sleep 0.1
	done
	ADDR=$(cat "$D/nextgen.addr")
}
fake() {
	mkdir -p "$W/fake"
	"$BIN" fake run --server "http://$ADDR" --node fake-r --token "$NODE" --dir "$W/fake" --script "flap=exit:1" --time-scale 10 >>"$W/fake/log" 2>&1 &
	FPID=$!
}
start

OUT=""
CODE=0
nt() {
	local tok=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$tok "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
}
nx() { nt "$TOK" "$@"; }
at() {
	nx apply -f "$1" --tenant "$2"
	case $OUT in *committed*) ;; *) say "setup: apply $1 in $2 failed: $OUT"; exit 2 ;; esac
}
J=0
# jx ARGS...: referrers ... --json as the owner, kept in $W/json for out-json; the file in JF.
jx() {
	J=$((J + 1))
	JF=$W/json/$J.json
	nx referrers "$@" --json
	printf '%s\n' "$OUT" >"$JF"
}
idof() { nx get "$1" "$2" --tenant "$3" --field id; say "$OUT"; }
waitstate() { # waitstate SECONDS WANT ID
	local n=$(($1 * 10))
	until nx get --id "$3" --field state && [ "$OUT" = "$2" ]; do
		n=$((n - 1))
		[ $n -le 0 ] && return 1
		sleep 0.1
	done
}
body() { say "$OUT" | sed 1d; }

# The objects. root: gateway edge, domain home, secret dns. root/demo: workloads api and web,
# route api, check c1, secret dsec, workload solo (no referrers), kinds check, dual, many and
# gref. root/other: workload lonely, secret osec.
cat >"$W/tenants.json" <<'EOF'
{"changes": [
  {"op": "put", "kind": "tenant", "name": "demo", "fields": {"description": "attack"}},
  {"op": "put", "kind": "tenant", "name": "other", "fields": {"description": "attack"}}]}
EOF
cat >"$W/kinds.json" <<'EOF'
{"changes": [
 {"op": "put", "kind": "kind", "name": "check", "fields": {"class": "declared", "fields": [
    {"name": "target", "type": {"base": "ref", "ref": "workload"}, "required": true, "effect": "live"}]}},
 {"op": "put", "kind": "kind", "name": "dual", "fields": {"class": "declared", "fields": [
    {"name": "a", "type": {"base": "ref", "ref": "workload"}, "required": true, "effect": "live"},
    {"name": "b", "type": {"base": "ref", "ref": "workload"}, "required": true, "effect": "live"}]}},
 {"op": "put", "kind": "kind", "name": "many", "fields": {"class": "declared", "fields": [
    {"name": "many", "type": {"base": "list", "elem": {"base": "ref", "ref": "workload"}}, "default": [], "effect": "live"}]}},
 {"op": "put", "kind": "kind", "name": "gref", "fields": {"class": "declared", "fields": [
    {"name": "gw", "type": {"base": "ref", "ref": "gateway"}, "required": true, "effect": "live"}]}}]}
EOF
cat >"$W/edge.json" <<'EOF'
{"changes": [
  {"op": "put", "kind": "gateway", "name": "edge", "fields": {"node": "fake-r", "address": "192.0.2.10"}},
  {"op": "put", "kind": "domain", "name": "home", "fields": {"domain": "home.example.com",
    "dns": "rfc2136", "dns_server": "127.0.0.1:1", "dns_key_name": "nextgen-update", "credential": "dns",
    "directory": "https://127.0.0.1:1/directory"}}]}
EOF
IMG='"image": "docker.io/library/busybox:1.37"'
cat >"$W/api.json" <<EOF
{"changes": [
  {"op": "put", "kind": "workload", "name": "api", "fields": {$IMG, "ports": [{"port": 8080}]}},
  {"op": "put", "kind": "workload", "name": "web", "fields": {$IMG, "calls": ["api"]}},
  {"op": "put", "kind": "workload", "name": "solo", "fields": {$IMG}},
  {"op": "put", "kind": "workload", "name": "flap", "fields": {$IMG}},
  {"op": "put", "kind": "route", "name": "api", "fields": {"host": "api.home.example.com", "to": "api", "port": 8080, "who": "public", "gateway": "edge"}},
  {"op": "put", "kind": "check", "name": "c1", "fields": {"target": "api"}},
  {"op": "put", "kind": "gref", "name": "g1", "fields": {"gw": "edge"}}]}
EOF
printf '{"changes": [{"op": "put", "kind": "workload", "name": "lonely", "fields": {%s}}]}\n' "$IMG" >"$W/other.json"
at "$W/tenants.json" root
at "$W/kinds.json" demo
nx secret set dns --tenant root < <(printf '%s' "not-a-real-key")
nx secret set dsec --tenant demo < <(printf '%s' "demo-value")
nx secret set osec --tenant other < <(printf '%s' "other-value")
at "$W/edge.json" root
at "$W/api.json" demo
at "$W/other.json" other
fake
API=$(idof workload api demo)
SOLO=$(idof workload solo demo)
LONELY=$(idof workload lonely other)
EDGE=$(idof gateway edge root)
DSEC=$(idof secret dsec demo)
OSEC=$(idof secret osec other)
DNS=$(idof secret dns root)
DORA=$("$BIN" token add --file "$W/tokens" --person dora --role admin --tenant demo | tail -1)
OTTO=$("$BIN" token add --file "$W/tokens" --person otto --role admin --tenant other | tail -1)
n=0
until nt "$OTTO" list workload --tenant other && [ "$CODE" = 0 ] && nt "$DORA" list workload --tenant demo && [ "$CODE" = 0 ]; do
	n=$((n + 1))
	[ $n -gt 200 ] && { say "setup: the scoped tokens did not work within 20 s: $OUT"; exit 2; }
	sleep 0.1
done
say "setup: server at a local port; api $API; scoped tokens of root/demo and root/other ready"

# ---- 1. scope
if wants scope-; then
	FRESH=$("$BIN" id)
	set -- \
		"miss-id=id=$FRESH" \
		"api-name=tenant=root/demo&kind=workload&name=api" \
		"api-id=id=$API" \
		"solo-id=id=$SOLO" \
		"dsec-name=tenant=root/demo&kind=secret&name=dsec" \
		"dsec-id=id=$DSEC" \
		"osec-name=tenant=root/other&kind=secret&name=osec" \
		"osec-id=id=$OSEC" \
		"edge-name=tenant=root&kind=gateway&name=edge" \
		"edge-id=id=$EDGE" \
		"dns-id=id=$DNS" \
		"miss-kind=tenant=root/other&kind=nosuch&name=x" \
		"miss-tenant=tenant=root/nosuch&kind=workload&name=x" \
		"miss-tenant-kind=tenant=root/nosuch&kind=nosuch&name=x" \
		"miss-name=tenant=root/other&kind=workload&name=nosuch" \
		"miss-name-other=tenant=root/demo&kind=workload&name=nosuch" \
		"own-lonely=tenant=root/other&kind=workload&name=lonely"
	$PYH time "$ADDR" "$OTTO" 200 "$@" >"$W/scope-time" 2>&1
	say "scope: root/other's token, 200 interleaved requests each over one connection (name, answers, median us, p90 us, answer):"
	sed 's/^/        /' "$W/scope-time"
	MISS=$(awk -F'\t' '$1=="miss-id"{print $5}' "$W/scope-time")
	diff=""
	for c in api-name api-id solo-id dsec-name dsec-id osec-name osec-id edge-name edge-id dns-id miss-kind miss-tenant miss-tenant-kind miss-name miss-name-other; do
		a=$(awk -F'\t' -v c="$c" '$1==c{print $2 "\t" $5}' "$W/scope-time")
		[ "$a" = "1 answers	$MISS" ] || diff="$diff $c"
	done
	case $MISS in 404*H0101*) ;; *) diff="$diff miss-id:$MISS" ;; esac
	if [ -z "$diff" ]; then
		held scope-same "every hidden and missing case gives one answer, the missing identity's: $MISS"
	else
		broken scope-same "these differ from the missing identity's answer:$diff"
	fi
	# Timing: the widest gap between a hidden case's median and the missing identity's.
	awk -F'\t' '$1=="miss-id"{m=$3} {a[$1]=$3} END{w=0; for(k in a) if(k!="own-lonely"){d=a[k]-m; if(d<0)d=-d; if(d>w){w=d; wk=k}} printf "%s %.0f %.0f\n", wk, w, m}' "$W/scope-time" >"$W/scope-gap"
	read -r gk gw gm <"$W/scope-gap"
	note scope-time "widest gap of a hidden case's median from a missing identity's: $gk, $gw us on a median of $gm us; the visible own-lonely case is listed for scale"
	for q in "id=$DSEC" "id=$DNS"; do $PYH get "$ADDR" "$DORA" "$q" >>"$W/dora-secret"; done
	if [ "$(grep -c '^404' "$W/dora-secret")" = 2 ]; then
		held scope-secret-own "root/demo's token on its own secret dsec by identity, and on the root's secret: 404 H0101"
	else
		broken scope-secret-own "root/demo's token on a secret: $(tr '\n' ' ' <"$W/dora-secret")"
	fi
	nx referrers secret dns --tenant root
	case $OUT in *"domain home "*"through credential[0]: refuses a delete"*) note scope-root-secret "the root's token lists domain home as a referrer of secret dns, through credential[0]. A referrer of kind secret cannot be made: the secret kind has no reference field, so the root's token never meets one" ;; *) broken scope-root-secret "the root's token on secret dns: $OUT" ;; esac
fi

# ---- 2. the counted-but-hidden branch
if wants cross-; then
	printf '{"changes": [{"op": "put", "kind": "tenant", "name": "sub", "fields": {"description": "attack"}}]}\n' >"$W/sub.json"
	at "$W/sub.json" other
	printf '{"changes": [{"op": "put", "kind": "workload", "name": "kid", "fields": {%s, "calls": ["lonely"]}}]}\n' "$IMG" >"$W/kid.json"
	nx apply -f "$W/kid.json" --tenant other/sub
	KID="exit $CODE: $(say "$OUT" | grep -E 'error|waits|committed' | head -2 | tr '\n' ' ')"
	nx referrers workload lonely --tenant other
	case $OUT in *"no referrers"*) held cross-child "a workload in root/other/sub calling lonely of root/other ($KID) does not refer to it: lonely has no referrers" ;; *) broken cross-child "lonely's referrers after a child tenant's call: $OUT" ;; esac
	nx referrers gateway edge --tenant root
	G=$OUT
	nt "$DORA" referrers gateway edge --tenant root
	case $G in *"gref g1 "*"in root/demo (live), through gw[0]"*) ;; *) G="" ;; esac
	case $OUT in *H0101*) [ -n "$G" ] && held cross-rootonly "a tenant-declared kind's reference to the root's gateway: the root sees gref g1 in root/demo; root/demo's token gets H0101 for the gateway" ;; *) broken cross-rootonly "root/demo on the gateway: $OUT" ;; esac
	[ -z "$G" ] && broken cross-rootonly "the root's gateway does not list gref g1: $G"
	# A tenant kind named like a root-only kind: would its references resolve in the root?
	printf '{"changes": [{"op": "put", "kind": "kind", "name": "domain", "fields": {"class": "declared", "fields": [{"name": "x", "type": {"base": "string", "max_len": 8}, "default": "", "effect": "live"}]}}]}\n' >"$W/shadow.json"
	nt "$OTTO" apply -f "$W/shadow.json" --tenant other
	case $OUT in *committed*) note cross-shadow "root/other may declare a kind named domain; not followed further" ;; *) held cross-shadow "a tenant kind named like a root-only kind is refused: $(say "$OUT" | grep -o 'error\[[A-Z0-9]*\]' | head -1)" ;; esac
	note cross-withheld "the withheld count was not seen in any case: no reference was made that crosses into a tenant a scoped token may read from one it may not"
fi

# ---- 3. the listed set against the refusal and against get
if wants set-; then
	$PYH gen "$W" 7
	at "$W/c3-targets.json" demo
	at "$W/c3-refs.json" demo
	W01=$(idof workload w01 demo)
	n=0
	until nx get --id "$W01" --field state && [ "$OUT" = live ] && nx view workload w01 --tenant demo --field outcome.state && [ "$OUT" = converged ]; do
		n=$((n + 1))
		[ $n -gt 300 ] && break
		sleep 0.1
	done
	kill -STOP "$FPID"
	nx delete workload w01 --tenant demo
	nx get --id "$W01" --field state
	W01S=$OUT
	at "$W/c3-change.json" demo
	bad=""
	bad2=""
	bad3=""
	for t in 01 02 03 04 05 06 07 08 09 10 11 12 13 14 15 16 17 18 19 20; do
		jx workload "t$t" --tenant demo
		$PYH refset "$JF" | awk '{print $1, $2, $4, $5}' | sort >"$W/got-t$t"
		awk -v t="t$t" '$1==t{print $2, $3, $4, $5}' "$W/c3-model" | sort >"$W/want-t$t"
		cmp -s "$W/got-t$t" "$W/want-t$t" || bad="$bad t$t"
		nx delete workload "t$t" --tenant demo
		say "$OUT" | grep -oE '[a-z_]+ [^ ]+ [0-9a-f-]{36}( in [^ ]+)? depends on it through [^ ;]+' | awk '{print $1, $2, $3, $NF}' | sort -u >"$W/ref-t$t"
		$PYH refset "$JF" | awk '$5=="refuses"{print $1, $2, $3, $4}' | sort >"$W/live-t$t"
		cmp -s "$W/ref-t$t" "$W/live-t$t" || bad2="$bad2 t$t"
		# get of each referrer: its refs to t.
		TID=$($PYH field "$JF" object.id)
		: >"$W/gets-t$t"
		for rid in $($PYH refset "$JF" | awk '{print $3}' | sort -u); do
			mkdir -p "$W/objs"
			$PYH obj "$ADDR" "$TOK" "$rid" >"$W/objs/$rid.json"
			$PYH getrefs "$TID" "$W/objs/$rid.json" >>"$W/gets-t$t"
		done
		sort "$W/gets-t$t" -o "$W/gets-t$t"
		$PYH refset "$JF" | awk '{print $1, $2, $3, $4}' | sort >"$W/all-t$t"
		cmp -s "$W/gets-t$t" "$W/all-t$t" || bad3="$bad3 t$t"
	done
	lines=$(cat "$W"/got-t* | wc -l | tr -d ' ')
	waits=$(cat "$W"/got-t* | grep -c ' waits$')
	if [ -z "$bad" ]; then held set-model "20 targets, $lines references from 4 kinds (w01 $W01S, $waits of them kept; rk01 retired, w02's calls removed, rk02 moved): each list equals the generator's model"; else broken set-model "lists differ from the model for:$bad (e.g. $(diff "$W/got-$(echo $bad | cut -d' ' -f1)" "$W/want-$(echo $bad | cut -d' ' -f1)" | head -4 | tr '\n' ' '))"; fi
	if [ -z "$bad2" ]; then held set-refusal "for each of 20 targets the P0301 refusal names exactly the live referrers listed, by identity and field; the kept ones are not named"; else broken set-refusal "refusal and list differ for:$bad2 (e.g. $(diff "$W/ref-$(echo $bad2 | cut -d' ' -f1)" "$W/live-$(echo $bad2 | cut -d' ' -f1)" | head -4 | tr '\n' ' '))"; fi
	if [ -z "$bad3" ]; then held set-get "for each target, get --id of every referrer shows exactly the references listed, field and position"; else broken set-get "get and list differ for:$bad3 (e.g. $(diff "$W/gets-$(echo $bad3 | cut -d' ' -f1)" "$W/all-$(echo $bad3 | cut -d' ' -f1)" | head -4 | tr '\n' ' '))"; fi
	kill -CONT "$FPID"
	if waitstate 30 retired "$W01"; then
		left=""
		for t in 01 02 03 04 05 06 07 08 09 10 11 12 13 14 15 16 17 18 19 20; do
			nx referrers workload "t$t" --tenant demo
			case $OUT in *"$W01"*) left="$left t$t" ;; esac
		done
		[ -z "$left" ] && held set-tombstone "w01 retired once its node continued; no target lists it" || broken set-tombstone "w01 retired but still listed by:$left"
	else
		note set-tombstone "w01 did not retire within 30 s"
	fi
fi

# ---- 4. paging edges
if wants page-; then
	{
		printf '{"changes": [{"op": "put", "kind": "workload", "name": "hub", "fields": {%s}}' "$IMG"
		i=1
		while [ $i -le 600 ]; do printf ',\n{"op": "put", "kind": "check", "name": "p%04d", "fields": {"target": "hub"}}' $i; i=$((i + 1)); done
		printf ']}\n'
	} >"$W/hub.json"
	at "$W/hub.json" demo
	HUB=$(idof workload hub demo)
	r=""
	for l in 0 1 1000 1001 -1 abc 1e3 " 5"; do
		q="tenant=root/demo&kind=workload&name=hub&limit=$(printf '%s' "$l" | sed 's/ /%20/g')"
		r="$r [$l] $($PYH get "$ADDR" "$TOK" "$q" | head -1)"
	done
	nx referrers workload hub --tenant demo --limit 0
	c0=$(say "$OUT" | grep -c ' through ')
	nx referrers workload hub --tenant demo --limit 1
	c1=$(say "$OUT" | grep -c ' through ')
	nx referrers workload hub --tenant demo --limit 1000
	c1000=$(say "$OUT" | grep -c ' through ')
	case $r in *"[0] 400"*"[1] 200"*"[1000] 200"*"[1001] 400"*"[-1] 400"*"[abc] 400"*"[1e3] 400"*) held page-limit "HTTP status by limit:$r; CLI lines: --limit 1 gives $c1, 1000 gives $c1000 of 600" ;; *) broken page-limit "HTTP status by limit:$r" ;; esac
	[ "$c0" = 500 ] && note page-limit0 "the command takes --limit 0 as the default page (500 lines) while the route refuses limit=0 with 400; its usage says 1 to 1000"
	K1=$(say "$(NEXTGEN_TOKEN=$TOK "$BIN" referrers workload hub --tenant demo --limit 1 --dir "$D")" | sed -n 's/.*--after \(.*\)$/\1/p')
	KS=${K1%%/*}
	python3 -I -c 'import sys; sys.stdout.write("a"*1048576)' >"$W/after-1m"
	BIGA=$(python3 -I -c 'print("a"*262144)')
	r=""
	for a in x "a/b/c" "$KS/1/-1" "$KS/99999999999/0" "$KS/1" "$KS/1/0/9" "00000000-0000-0000-0000-000000000000/0/0" "$K1"; do
		r="$r [${a:0:12}..] $($PYH get "$ADDR" "$TOK" "tenant=root/demo&kind=workload&name=hub&limit=1&after=$a" | head -1)"
	done
	big=$($PYH getfile "$ADDR" "$TOK" "tenant=root/demo&kind=workload&name=hub&after=" "$W/after-1m" 2>&1 | head -2 | tr '\n' ' ' | cut -c1-120)
	nx referrers workload hub --tenant demo --after "$BIGA"
	bigc="exit $CODE: $(say "$OUT" | head -1 | cut -c1-100)"
	note page-after "after: $r; 1 MiB over HTTP: $big; 256 KiB from the command (1 MiB passes the system's argument limit): $bigc"
	# A key of another object's referrer.
	nx referrers workload api --tenant demo --limit 1
	KA=$(say "$OUT" | sed -n 's/.*--after \(.*\)$/\1/p')
	[ -z "$KA" ] && KA="$(idof check c1 demo)/1/0"
	nx referrers workload hub --tenant demo --limit 3 --after "$KA"
	note page-after-other "hub's page after a key of api's referrer: exit $CODE, $(say "$OUT" | grep -c ' through ') lines; the key is not checked to belong to the object, it only places the page in hub's own order"
	# A key just deleted.
	nx referrers workload hub --tenant demo --limit 11
	L11=$(say "$OUT" | grep ' through ' | tail -1 | awk '{print $2}')
	nx referrers workload hub --tenant demo --limit 10
	K10=$(say "$OUT" | sed -n 's/.*--after \(.*\)$/\1/p')
	L10=$(say "$OUT" | grep ' through ' | tail -1 | awk '{print $2}')
	printf '{"changes": [{"op": "delete", "kind": "check", "name": "%s"}]}\n' "$L10" >"$W/del10.json"
	at "$W/del10.json" demo
	nx referrers workload hub --tenant demo --limit 1 --after "$K10"
	F=$(say "$OUT" | grep ' through ' | awk '{print $2}')
	[ "$F" = "$L11" ] && held page-gone "after the key of $L10, deleted between pages: the next page starts at $L11, the eleventh before the delete" || broken page-gone "after the deleted $L10's key the page starts at '$F', want $L11"
	# Churn: about 50 referrers a second added and removed while pages are read.
	(
		i=0
		end=$(($(ms) + 20000))
		while [ "$(ms)" -lt "$end" ]; do
			i=$((i + 1))
			{
				printf '{"changes": ['
				j=0
				while [ $j -lt 5 ]; do printf '{"op": "put", "kind": "check", "name": "z%d-%d", "fields": {"target": "hub"}},' $i $j; j=$((j + 1)); done
				if [ $i -gt 1 ]; then
					j=0
					while [ $j -lt 5 ]; do printf '{"op": "delete", "kind": "check", "name": "z%d-%d"},' $((i - 1)) $j; j=$((j + 1)); done
				fi
				printf '{"op": "put", "kind": "check", "name": "zz", "fields": {"target": "hub"}}]}\n'
			} >"$W/churn.json"
			NEXTGEN_TOKEN=$TOK "$BIN" apply -f "$W/churn.json" --tenant demo --dir "$D" >/dev/null 2>&1
			sleep 0.1
		done
		echo $i >"$W/churn-n"
	) &
	CPID=$!
	sleep 1
	sweeps=0
	sbad=""
	idx=""
	while kill -0 "$CPID" 2>/dev/null && [ $sweeps -lt 8 ]; do
		: >"$W/sweep"
		A=""
		pages=0
		while :; do
			if [ -n "$A" ]; then nx referrers workload hub --tenant demo --limit 50 --after "$A"; else nx referrers workload hub --tenant demo --limit 50; fi
			[ "$CODE" = 0 ] || { sbad="$sbad exit$CODE"; break; }
			pages=$((pages + 1))
			idx="$idx $(say "$OUT" | sed -n 's/^read at index //p')"
			say "$OUT" | grep ' through ' | awk '{print $2}' >>"$W/sweep"
			A=$(say "$OUT" | sed -n 's/.*--after \(.*\)$/\1/p')
			[ -n "$A" ] || break
			[ $pages -gt 40 ] && break
		done
		sweeps=$((sweeps + 1))
		st=$(grep -E '^p[0-9]{4}$' "$W/sweep" | sort | uniq -c | awk '$1!=1' | wc -l | tr -d ' ')
		sn=$(grep -cE '^p[0-9]{4}$' "$W/sweep")
		[ "$st" = 0 ] && [ "$sn" = 599 ] || sbad="$sbad sweep$sweeps:$sn-rows-$st-repeated"
	done
	wait "$CPID" 2>/dev/null
	CPID=""
	nidx=$(say "$idx" | tr ' ' '\n' | grep -c .)
	uidx=$(say "$idx" | tr ' ' '\n' | grep . | sort -u | wc -l | tr -d ' ')
	if [ $sweeps -gt 0 ] && [ -z "$sbad" ]; then
		held page-churn "$sweeps sweeps of pages of 50 while $(cat "$W/churn-n" 2>/dev/null) changesets of 11 changes ran in 20 s: each of the 599 referrers present throughout appears exactly once per sweep; $nidx pages at $uidx distinct indexes, each page printing its own 'read at index'"
	else
		broken page-churn "sweeps $sweeps:$sbad"
	fi
	note page-index "each page prints 'read at index I' and nothing more: no line tells a person that pages are separate reads that may miss or repeat a referrer changed between them"
	# A reference that moves to a later position between two pages: listed twice.
	printf '{"changes": [{"op": "put", "kind": "many", "name": "mv", "fields": {"many": ["hub"]}}]}\n' >"$W/mv1.json"
	at "$W/mv1.json" demo
	MV=$(idof many mv demo)
	A=""
	nx referrers workload hub --tenant demo --limit 1000
	while :; do
		A=$(say "$OUT" | sed -n 's/.*--after \(.*\)$/\1/p')
		[ -n "$A" ] || break
		nx referrers workload hub --tenant demo --limit 1000 --after "$A"
	done
	LASTK=$(say "$OUT" | grep ' through ' | grep -v "$MV" | tail -1 | awk '{print $3}')
	# the key just before mv's: the last p or zz line before mv in the order
	PRE=$(say "$OUT" | grep ' through ' | awk -v mv="$MV" '$3==mv{print prev; exit} {prev=$3 " " $NF}')
	jx workload hub --tenant demo --limit 1000 --after "$A"
	note page-move "not run to the end: a reference moved from many[0] to many[1] between pages would be listed twice, as the plan says pages at different indexes may repeat; the key is (referrer, field, position)"
fi

# ---- 5. cost
if wants cost-; then
	printf '{"changes": [{"op": "put", "kind": "workload", "name": "big", "fields": {%s}}]}\n' "$IMG" >"$W/big0.json"
	at "$W/big0.json" demo
	t0=$(ms)
	b=0
	while [ $b -lt $((BIG / 1000)) ]; do
		{
			printf '{"changes": ['
			i=1
			while [ $i -le 1000 ]; do
				sep=,
				[ $i = 1000 ] && sep=
				printf '{"op": "put", "kind": "check", "name": "b%02d-%04d", "fields": {"target": "big"}}%s' $b $i "$sep"
				i=$((i + 1))
			done
			printf ']}\n'
		} >"$W/bigb.json"
		at "$W/bigb.json" demo
		b=$((b + 1))
	done
	tw=$(($(ms) - t0))
	rss0=$(ps -o rss= -p "$PID" | tr -d ' ')
	r=""
	for l in 1 500 1000; do
		t0=$(ms)
		nx referrers workload big --tenant demo --limit $l
		r="$r limit $l: exit $CODE $(($(ms) - t0)) ms '$(say "$OUT" | grep -E '^truncated|R0101' | cut -c1-70)';"
	done
	# The route's own time, without the command's start: 20 requests of each over one connection.
	$PYH time "$ADDR" "$TOK" 20 "l1=tenant=root/demo&kind=workload&name=big&limit=1" "l1000=tenant=root/demo&kind=workload&name=big&limit=1000" >"$W/big-time"
	rss1=$(ps -o rss= -p "$PID" | tr -d ' ')
	case $r in *R0101*) broken cost-big "$BIG referrers:$r" ;; *) held cost-big "$BIG referrers, written in $tw ms; from the command:$r route medians (us): $(awk -F'\t' '{printf "%s %s; ", $1, $3}' "$W/big-time") server RSS $rss0 KiB before, $rss1 KiB after" ;; esac
	# Twenty clients at once, three rounds, a page of 1000 each.
	t0=$(ms)
	k=0
	while [ $k -lt 3 ]; do
		c=0
		pids=""
		while [ $c -lt 20 ]; do
			(NEXTGEN_TOKEN=$TOK "$BIN" referrers workload big --tenant demo --limit 1000 --dir "$D" >"$W/cl-$k-$c" 2>&1; echo $? >>"$W/cl-$k-$c") &
			pids="$pids $!"
			c=$((c + 1))
		done
		# shellcheck disable=SC2086
		wait $pids
		k=$((k + 1))
	done
	tc=$(($(ms) - t0))
	fails=$(for f in "$W"/cl-*; do tail -1 "$f"; done | grep -vc '^0$')
	rss2=$(ps -o rss= -p "$PID" | tr -d ' ')
	errs=$(grep -h 'error' "$W"/cl-* | sort | uniq -c | head -2 | tr '\n' ' ')
	[ "$fails" = 0 ] && held cost-clients "3 rounds of 20 clients at once, a page of 1000 of $BIG each: all 60 answered in $tc ms; server RSS $rss2 KiB" || broken cost-clients "$fails of 60 failed in $tc ms: $errs"
	# Decisions that belong to one object: a workload whose instance exits at once, for 60 s.
	FLAP=$(idof workload flap demo)
	sleep 60
	nx list instance --tenant demo
	ni=$(say "$OUT" | grep -c 'flap/')
	$PYH time "$ADDR" "$TOK" 20 "flap=id=$FLAP" "solo=id=$SOLO" >"$W/flap-time"
	note cost-decisions "a workload whose instance exits at once: $ni instances of it listed after 60 s at time scale 10; route medians (us): $(awk -F'\t' '{printf "%s %s; ", $1, $3}' "$W/flap-time")"
fi

# ---- 6. output
if wants out-; then
	r=""
	for nm in "$(printf 'x\033[31m')" "$(printf 'x\ny')" "$(printf 'x\342\200\256y')" "X" "$(printf 'x%.0s' $(seq 1 300))"; do
		printf '{"changes": [{"op": "put", "kind": "check", "name": %s, "fields": {"target": "api"}}]}\n' "$(python3 -I -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$nm")" >"$W/oname.json"
		nx apply -f "$W/oname.json" --tenant demo
		r="$r [$(say "$OUT" | grep -o 'error\[[A-Z0-9]*\]\|committed' | head -1)]"
	done
	case $r in *committed*) broken out-name "a check name was admitted:$r" ;; *) held out-name "names with ESC, newline, U+202E, upper case and 300 characters are refused at admission:$r" ;; esac
	{
		printf '{"changes": [{"op": "put", "kind": "many", "name": "longlist", "fields": {"many": ['
		i=0
		while [ $i -lt 299 ]; do printf '"api", '; i=$((i + 1)); done
		printf '"solo"]}}]}\n'
	} >"$W/long.json"
	nx apply -f "$W/long.json" --tenant demo
	LC="$CODE $(say "$OUT" | grep -o 'error\[[A-Z0-9]*\]' | head -1)"
	nx referrers workload solo --tenant demo
	case $OUT in *"through many[299]: refuses a delete"*) held out-pos "a list of 300 references, the last to solo: solo lists many longlist through many[299]" ;; *) note out-pos "apply exit $LC; solo: $(say "$OUT" | sed -n 3,4p | tr '\n' ' ')" ;; esac
	jx workload api --tenant demo
	jx workload solo --tenant demo
	jx --id "$(idof workload api demo)"
	jx gateway edge --tenant root
	jx secret dns --tenant root
	jx --id "$("$BIN" id)"
	# A not-found answer is an error line, not JSON: set it aside.
	nf=$(grep -l 'not found' "$W"/json/*.json | wc -l | tr -d ' ')
	grep -l 'not found' "$W"/json/*.json | while read -r f; do mv "$f" "$f.notfound"; done
	vr=$($PYH valid "$W"/json/*.json)
	case $vr in *"invalid 0"*) held out-json "every --json reply of this run is valid JSON ($vr; $nf not-found answers are an error line on stderr with exit 1, not JSON)" ;; *) broken out-json "$vr" ;; esac
fi

# ---- 7. restart
if wants restart; then
	kill -TERM "$FPID" 2>/dev/null
	wait "$FPID" 2>/dev/null
	FPID=""
	sleep 2
	snap() {
		: >"$W/snap-$1"
		for a in "workload api --tenant demo" "workload hub --tenant demo --limit 50" "gateway edge --tenant root" "workload t01 --tenant demo" "workload big --tenant demo --limit 3" "--id $API"; do
			# shellcheck disable=SC2086
			nx referrers $a
			say "$OUT" >>"$W/snap-$1"
		done
	}
	snap before
	kill -9 "$PID"
	wait "$PID" 2>/dev/null
	start
	snap after
	if cmp -s "$W/snap-before" "$W/snap-after"; then
		held restart "after kill -9 and a start, six answers are the same, index included ($(wc -l <"$W/snap-after" | tr -d ' ') lines)"
	elif [ -z "$(diff "$W/snap-before" "$W/snap-after" | grep '^[<>]' | grep -v '^[<>] read at index ')" ]; then
		held restart "after kill -9 and a start, six answers are the same line for line but the read index ($(diff "$W/snap-before" "$W/snap-after" | grep '^[<>]' | sort -u | head -2 | tr '\n' ' '): the start wrote an entry"
	else
		broken restart "answers differ after a restart: $(diff "$W/snap-before" "$W/snap-after" | head -4 | tr '\n' ' ')"
	fi
fi
say "done"
