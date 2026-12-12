#!/usr/bin/env bash
# first-admit.sh: the built-in sign-in's control plane half (plans/first-fifteen-minutes.md,
# slice 7), with one fake node and no gateway: `nextgen sign-in admit`, list and end; what the
# node is sent and when it stops being sent it; members routes and their plan; who may admit;
# the cap of live sign-ins per person; history; and that no code is in a log line.
#
#   scripts/first-admit.sh                    # builds the binary
#   NEXTGEN=bin/nextgen scripts/first-admit.sh
#   FIRST_ADMIT_SKIP_CP=1 ...                 # leave out step 7's run of scripts/sign-in-cp.sh
#
# It needs bash 3.2 and python3. Tokens go through the environment, never a command line.
set -u

cd "$(dirname "$0")/.."
TMPROOT=${TMPDIR:-/tmp}
WORK=$(mktemp -d "${TMPROOT%/}/first-admit.XXXXXX")
PRIV=$WORK.private # the fake node's dump of what it was sent, codes included. Removed at exit.
mkdir -p "$PRIV" && chmod 700 "$PRIV"
TOK=$WORK/tokens
D=$WORK/main
PIDS=""
STEP=""

say() { printf '%s\n' "$*"; }
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
cleanup() { for p in $PIDS; do kill -9 "$p" 2>/dev/null; done; wait 2>/dev/null; rm -rf "$PRIV"; }
trap cleanup EXIT

if [ -n "${NEXTGEN:-}" ]; then
	BIN=$NEXTGEN
else
	BIN=$WORK/nextgen
	nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen || fail "go build"
fi
"$BIN" debug protocol --check >/dev/null || fail "the node protocol's schema is not the pinned one"

OUT=""
CODE=0
# as WHO WANT ARGS...: a client command with WHO's token, from the environment.
as() {
	local who=$1 want=$2 tok
	shift 2
	tok=$(eval "printf '%s' \"\$TOKEN_$who\"")
	OUT=$(NEXTGEN_TOKEN=$tok "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	printf '$ [%s] nextgen %s\n%s\n' "$who" "$*" "$OUT" >>"$WORK/outputs.log"
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "[$who] nextgen $* exited $CODE, want $want: $OUT"
}
nx() { local want=$1; shift; as owner "$want" "$@"; }
need() { case $OUT in *"$1"*) ;; *) fail "${2:-output} lacks \"$1\": $OUT" ;; esac; }
lacks() { case $OUT in *"$1"*) fail "${2:-output} has \"$1\": $OUT" ;; esac; }
show() { say "$OUT" | grep -E "$1" | sed 's/^/    /'; }
inlog() {
	local i=0
	until grep -Eq -- "$3" "$2" 2>/dev/null; do
		i=$((i + 1))
		[ $i -gt $(($1 * 10)) ] && fail "after $1 s, $2 has no /$3/: $(tail -20 "$2" 2>/dev/null)"
		sleep 0.1
	done
}
last() { nx 0 status --field last; LAST=$OUT; }
# code: a new code of the form the sign-in page shows.
code() { python3 -I -c 'import secrets; a="ABCDEFGHJKMNPQRSTUVWXYZ23456789"; print("".join(secrets.choice(a) for _ in range(8)))'; }
# sent CODE yes|no SECS: wait until the fake node was last sent CODE in a live sign-in (yes)
# or not (no); print how long that took, in ms.
cat >"$WORK/sent.py" <<'PY'
import json, sys, time
path, code, want, secs = sys.argv[1], sys.argv[2], sys.argv[3] == "yes", float(sys.argv[4])
start = time.monotonic()
while True:
    try:
        d = json.load(open(path)) or []
        codes = {l["code"] for s in d for l in ((s.get("built_in") or {}).get("live") or [])}
        ok = (code in codes) == want
    except Exception:
        ok = False
    took = int((time.monotonic() - start) * 1000)
    if ok:
        print(took)
        sys.exit(0)
    if took > secs * 1000:
        print(took)
        sys.exit(1)
    time.sleep(0.01)
PY
sent() { MS=$(python3 -I "$WORK/sent.py" "$PRIV/fake-a.json" "$1" "$2" "$3") || fail "after $MS ms, code $(say "$1" | cut -c1-2)… is not $([ "$2" = yes ] && say sent || say "gone") in what fake-a was last sent"; }
# admit WHO CODE [ARGS]: admit with --yes; ID is the sign-in's identity.
admit() {
	local who=$1 c=$2
	shift 2
	as "$who" 0 sign-in admit "$c" --yes "$@"
	need "admitted: sign-in" "admit's output"
	ID=$(say "$OUT" | sed -n 's/^admitted: sign-in [^ ]* (\([^)]*\)).*/\1/p')
	[ -n "$ID" ] || fail "admit printed no identity: $OUT"
}

TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_helper=$("$BIN" token add --file "$TOK" --person owner --agent helper --role admin | tail -1)
TOKEN_fake_a=$("$BIN" token add --file "$TOK" --node fake-a | tail -1)
[ -n "$TOKEN_owner" ] && [ -n "$TOKEN_helper" ] && [ -n "$TOKEN_fake_a" ] || fail "token add printed no token"

mkdir -p "$D"
NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >>"$D.out" 2>>"$D.err" &
SPID=$!
PIDS="$PIDS $SPID"
i=0
while [ ! -f "$D/nextgen.addr" ]; do
	kill -0 "$SPID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
	i=$((i + 1))
	[ $i -gt 300 ] && fail "server not ready within 30 s"
	sleep 0.1
done
URL="http://$(cat "$D/nextgen.addr")"
mkdir -p "$WORK/fake-a"
NEXTGEN_TEST_HOOKS=1 NEXTGEN_TOKEN="$TOKEN_fake_a" "$BIN" fake run --server "$URL" --node fake-a --dir "$WORK/fake-a" \
	--script page=listen:8080 --test-sign-ins-out "$PRIV/fake-a.json" >>"$WORK/fake-a/log" 2>&1 &
PIDS="$PIDS $!"

step "1. A route with no who: members, private, and its plan"
sed 's/NAME/app/' examples/stage2/tenant.json >"$WORK/tenant.json"
nx 0 apply -f "$WORK/tenant.json" --tenant root
printf '%s' "bm90LWEtcmVhbC10c2lnLWtleQ==" >"$PRIV/in"
nx 0 secret set tsig --tenant root <"$PRIV/in"
printf '{"changes":[
	{"op":"put","kind":"gateway","name":"gw","fields":{"node":"fake-a","address":"192.0.2.10","sign_in_host":"sign-in.d.example.com"}},
	{"op":"put","kind":"domain","name":"d","fields":{"domain":"d.example.com","dns":"rfc2136","credential":"tsig","dns_server":"127.0.0.1:1","dns_key_name":"k"}}]}' >"$WORK/edge.json"
nx 0 apply -f "$WORK/edge.json" --tenant root
printf '{"changes":[
	{"op":"put","kind":"workload","name":"page","fields":{"image":"docker.io/library/busybox:1.37","ports":[{"port":8080}]}},
	{"op":"put","kind":"route","name":"page","fields":{"host":"page.d.example.com","to":"page","port":8080,"gateway":"gw"}}]}' >"$WORK/page.json"
nx 0 plan -f "$WORK/page.json" --tenant app
need '"members"    (default)' "the route's who"
need '"private"    (default)' "the route's where"
need "who: members: persons with a grant, of any role but node, on tenant root/app or a tenant above it; today 1: owner" "the plan's members"
need "its limits: only a person whose token holds on the root can admit a browser" "decision 5's limit"
need "sign-in: at https://sign-in.d.example.com on gateway gw, which shows a browser a code of 8 characters" "the sign-in host"
show 'who \(|where \(|who: members|its limits|sign-in: at'
nx 0 apply -f "$WORK/page.json" --tenant app
inlog 10 "$WORK/fake-a/log" "members: 1"
say "PASS 7.1 a route with no who is planned as members and private, and the plan names the owner as its one member"

step "2. Admit: one sign-in, sent within a second, listed with its end"
python3 -I "$WORK/sent.py" "$PRIV/fake-a.json" none no 10 >/dev/null
i=0
until python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d and d[0].get("built_in") is not None else 1)' "$PRIV/fake-a.json" 2>/dev/null; do
	i=$((i + 1))
	[ $i -gt 100 ] && fail "fake-a was sent no built-in sign-in for gateway gw in 10 s: $(grep -E 'sign-in' "$D.out" "$D.err" | tail -5)"
	sleep 0.1
done
say "fake-a is sent gateway gw's built-in sign-in, with no live sign-in in it"
C1=$(code)
last
B4=$LAST
printf 'n\n' | NEXTGEN_TOKEN=$TOKEN_owner "$BIN" sign-in admit "$C1" --dir "$D" >"$WORK/no.out" 2>&1 && fail "admit answered n admitted: $(cat "$WORK/no.out")"
grep -q "admit the browser that shows this code as owner, until " "$WORK/no.out" || fail "admit did not say who and until when: $(cat "$WORK/no.out")"
grep -q "on gateway gw" "$WORK/no.out" || fail "admit did not name the gateway: $(cat "$WORK/no.out")"
grep -q "not admitted; nothing was written" "$WORK/no.out" || fail "admit answered n: $(cat "$WORK/no.out")"
last
[ "$LAST" = "$B4" ] || fail "admit answered n moved the index from $B4 to $LAST"
sed 's/^/    /' "$WORK/no.out"
say "    (answered n: nothing written, the index stays $B4)"
LC1=$(printf '%s-%s' "$(say "$C1" | cut -c1-4)" "$(say "$C1" | cut -c5-8)" | tr 'A-Z' 'a-z')
admit owner "$LC1"
ID1=$ID
show '^admitted'
sent "$C1" yes 1
say "    fake-a was sent it $MS ms after admit returned (typed in lower case with a hyphen, sent upper case)"
nx 0 get --id "$ID1" --field index
AT=$OUT
nx 0 get --id "$ID1" --field writer
[ "$OUT" = owner ] || fail "the sign-in's writer is $OUT, not owner"
nx 0 list sign_in --tenant root
[ "$(say "$OUT" | grep -c 'si-')" = 1 ] || fail "not one sign_in object: $OUT"
say "    one sign_in object, written by owner at index $AT"
nx 0 sign-in list
need "$ID1" "the list"
need "live, ends " "the list's end"
show "$ID1"
say "PASS 7.2 admit writes one sign-in; the fake node is sent it within a second; list shows it with its end"

step "3. Its end: by sign-in end, and by its own end"
C2=$(code)
admit owner "$C2"
ID2=$ID
sent "$C2" yes 1
nx 0 sign-in end "$ID2"
need "ended: sign-in $ID2"
sent "$C2" no 1
say "    sign-in end: fake-a stopped being sent it $MS ms after end returned"
sent "$C1" yes 0
C3=$(code)
admit owner "$C3" --test-lifetime 3s
ID3=$ID
ENDS=$(say "$OUT" | sed -n 's/^admitted: .*, until \([^,]*\), on .*/\1/p')
sent "$C3" yes 1
sent "$C3" no 6
# How long after its end: the sessions also send every 5 s, so without the due at the end
# this is anywhere up to 5 s.
AFTER=$(python3 -I -c 'import datetime, sys
e = datetime.datetime.strptime(sys.argv[1], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)
print(int((datetime.datetime.now(datetime.timezone.utc) - e).total_seconds() * 1000))' "$ENDS")
[ -n "$AFTER" ] && [ "$AFTER" -le 1000 ] || fail "fake-a stopped being sent the sign-in ${AFTER:-?} ms after its end ($ENDS), more than a second"
say "    its own end ($ENDS, 3 s after admit): fake-a stopped being sent it within $AFTER ms of that end"
sent "$C1" yes 0
nx 0 sign-in list
need "ended " "the list"
say "$OUT" | grep -q "$ID3.*ended " || fail "sign-in $ID3 is not listed as ended: $OUT"
show "$ID3"
say "    the ended sign-in's object stays until its person's next admit or end, which deletes it: no controller deletes a person's object"
say "PASS 7.3 end, and separately the sign-in's own end, take it out of what the node is sent"

step "4. A second person: their token added, a browser admitted, the token removed"
TOKEN_second=$("$BIN" token add --file "$TOK" --person second --role admin | tail -1)
[ -n "$TOKEN_second" ] || fail "token add printed no token"
i=0
until as second any status --field last && [ "$CODE" = 0 ]; do
	i=$((i + 1))
	[ $i -gt 50 ] && fail "the second person's token was not taken in 5 s: $OUT"
	sleep 0.1
done
C4=$(code)
admit second "$C4"
ID4=$ID
need "for second"
sent "$C4" yes 1
"$BIN" token remove --file "$TOK" --person second >/dev/null || fail "token remove"
sent "$C4" no 10
say "    their token removed: fake-a stopped being sent their sign-in $MS ms later"
sent "$C1" yes 0
say "    the owner's is still sent"
say "PASS 7.4 a second person's token is added and they admit a browser; their token is removed; their sign-in is no longer sent, and the owner's is"

step "5. Who may not admit, and a code of the wrong form"
TOKEN_carol=$("$BIN" token add --file "$TOK" --person carol --role admin --tenant app | tail -1)
[ -n "$TOKEN_carol" ] || fail "token add printed no token"
sleep 1.5
last
B5=$LAST
C5=$(code)
as helper 2 sign-in admit "$C5" --yes
need "A0101" "an agent's admit"
show A0101
as fake_a 2 sign-in admit "$C5" --yes
need "A0101" "a node's admit"
show A0101
as carol 2 sign-in admit "$C5" --yes
need "A0101" "a token bound below the root"
show A0101
for bad in HELLO ABCD-EFG1 ABCDEFGHI ABCDEFGO "ABC DEFGH"; do
	nx 2 sign-in admit "$bad" --yes
	need "error[P0104]" "a code of the wrong form ($bad)"
	lacks "$bad" "the refusal"
done
show P0104
last
[ "$LAST" = "$B5" ] || fail "a refused admit moved the index from $B5 to $LAST"
printf '{"changes":[{"op":"put","kind":"sign_in","name":"mine","fields":{"person":"x","code":"ABCDEFGH","made":"2026-01-01T00:00:00Z","ends":"2099-01-01T00:00:00Z"}}]}' >"$WORK/own.json"
nx 2 apply -f "$WORK/own.json" --tenant root
need "error[P0408]" "a sign_in put through apply"
show P0408
printf '{"changes":[{"op":"delete","kind":"sign_in","name":"%s"}]}' "$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" get --id "$ID1" --field name --dir "$D")" >"$WORK/del.json"
nx 2 apply -f "$WORK/del.json" --tenant root
need "error[P0408]" "a sign_in deleted through apply"
last
[ "$LAST" = "$B5" ] || fail "a refused write moved the index from $B5 to $LAST"
say "    the index stays $B5"
say "PASS 7.5 admit with an agent's token, a node's token and a made-up code of the wrong form are each refused, and nothing is written"

step "6. The cap: 64 live sign-ins for one person"
nx 0 sign-in list
n=$(say "$OUT" | grep -c 'live, ends')
while [ "$n" -lt 64 ]; do
	admit owner "$(code)"
	n=$((n + 1))
done
need "; 64 live" "the 64th admit"
last
B6=$LAST
nx 2 sign-in admit "$(code)" --yes
need "error[Q0105]" "the 65th"
need "owner has 64 live sign-ins, the most one person may have" "the 65th"
show Q0105
last
[ "$LAST" = "$B6" ] || fail "the refused 65th moved the index from $B6 to $LAST"
as second 2 sign-in admit "$(code)" --yes
nx 0 sign-in end "$ID1"
admit owner "$C1"
ID1=$ID
need "; 64 live" "an admit after one ended"
sent "$C1" yes 1
say "    one ended, the next admit is taken; 64 sent to fake-a"
say "PASS 7.6 the sixty-fifth live sign-in of one person is refused"

step "7. With an identity provider: scripts/sign-in-cp.sh"
if [ "${FIRST_ADMIT_SKIP_CP:-}" = 1 ]; then
	say "left out (FIRST_ADMIT_SKIP_CP=1): 7.7 not shown"
else
	SIGNIN_PORT=$((20000 + RANDOM % 20000)) NEXTGEN=$BIN bash scripts/sign-in-cp.sh >"$WORK/sign-in-cp.log" 2>&1 || fail "scripts/sign-in-cp.sh: $(tail -5 "$WORK/sign-in-cp.log")"
	grep -q "sign-in-cp: every step passed" "$WORK/sign-in-cp.log" || fail "sign-in-cp.sh did not pass"
	grep -E "^PASS|every step" "$WORK/sign-in-cp.log" | tail -3 | sed 's/^/    /'
	say "PASS 7.7 with an identity provider declared, a signed-in route is sent the provider's entry as before, and scripts/sign-in-cp.sh passes"
fi

step "8. History, and no code in a log line"
nx 0 history --id "$ID1"
need "owner" "the history's writer"
need "made = " "the history's time"; show 'by owner|made = '
nx 0 history --id "$ID4"
need "second" "the history's writer"
need "made = " "the history's time"; show 'by second|made = '
nx 0 decisions --from 1.0
say "$OUT" >"$WORK/decisions.out"
codes=$(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print("\n".join(l["code"] for s in d for l in s["built_in"]["live"]))' "$PRIV/fake-a.json")
codes=$(printf '%s\n%s\n%s\n%s\n%s\n' "$codes" "$C1" "$C2" "$C3" "$C4")
hits=$(grep -lF -- "$codes" "$D.out" "$D.err" "$WORK/fake-a/log" "$WORK/decisions.out" 2>/dev/null)
[ -z "$hits" ] || fail "a code is in: $hits"
say "    searched the server's log, the fake node's log and every decision for $(say "$codes" | sort -u | wc -l | tr -d ' ') codes: none is there"
grep -h 'sign-in:' "$D.out" | head -2 | sed 's/^/    /'
say "PASS 7.8 history shows who admitted each sign-in and when; no code is in any diagnosis or log line"

say ""
say "first-admit: every step passed"
rm -rf "$WORK"
