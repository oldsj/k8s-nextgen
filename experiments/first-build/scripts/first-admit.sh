#!/usr/bin/env bash
# first-admit.sh: the built-in sign-in's control plane half (plans/first-fifteen-minutes.md,
# slice 7), with one fake node and no gateway: `nextgen sign-in admit`, list and end; what the
# node is sent and when it stops being sent it; members routes and their plan; who may admit;
# the cap of live sign-ins per person; history; and that no code is in a log line. Steps 9 to
# 11 are the three fixes of "Build log: sign1": a code a live sign-in holds is not admitted
# again; a code is sent for five minutes after its admit, and the sign-in without it after;
# a tenant admin's plan of a members route names nobody above the tenant.
#
# Step 10 runs a second control plane whose code life is shortened under the test hooks
# (NEXTGEN_TEST_SIGN_IN_CODE_FOR), with a second fake node, and a gateway in its snapshot test
# mode on loopback, fed what that fake node was sent: the script plays the agent's relay. A
# curl cookie jar is the browser. It also admits a sign-in whose life is shortened and longer
# than its code's, whose code must go at the code's end (plans/release-11.md, slice B).
#
#   scripts/first-admit.sh                    # builds the binary
#   NEXTGEN=bin/nextgen scripts/first-admit.sh
#   FIRST_ADMIT_SKIP_CP=1 ...                 # leave out step 7's run of scripts/sign-in-cp.sh
#
# It needs bash 3.2, python3, curl and openssl. Tokens go through the environment, never a
# command line.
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
	printf '$ [%s] nextgen %s\n%s\n' "$who" "$(hide "$*")" "$OUT" >>"$WORK/outputs.log"
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "[$who] nextgen $(hide "$*") exited $CODE, want $want: $OUT"
}
# hide ARGS: ARGS with each word of a code's form cut to its first two characters, so neither
# the outputs log nor a failure prints a code.
hide() { say "$1" | sed -E 's/(^| )([A-HJKMNP-Z2-9]{2})[A-HJKMNP-Z2-9]{6}( |$)/\1\2…\3/g; s/(^| )([a-hjkmnp-z2-9]{2})[a-hjkmnp-z2-9]{2}-[a-hjkmnp-z2-9]{4}( |$)/\1\2…\3/g'; }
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
# SENT is the dump sent reads: fake-a's, or in step 10 fake-b's.
SENT=$PRIV/fake-a.json
sent() { MS=$(python3 -I "$WORK/sent.py" "$SENT" "$1" "$2" "$3") || fail "after $MS ms, code $(say "$1" | cut -c1-2)… is not $([ "$2" = yes ] && say sent || say "gone") in what $(basename "$SENT" .json) was last sent"; }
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
codes=$(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print("\n".join(l["code"] for s in d for l in s["built_in"]["live"] if l["code"]))' "$PRIV/fake-a.json")
codes=$(printf '%s\n%s\n%s\n%s\n%s\n' "$codes" "$C1" "$C2" "$C3" "$C4")
hits=$(grep -lF -- "$codes" "$D.out" "$D.err" "$WORK/fake-a/log" "$WORK/decisions.out" 2>/dev/null)
[ -z "$hits" ] || fail "a code is in: $hits"
say "    searched the server's log, the fake node's log and every decision for $(say "$codes" | sort -u | wc -l | tr -d ' ') codes: none is there"
grep -h 'sign-in:' "$D.out" | head -2 | sed 's/^/    /'
say "PASS 7.8 history shows who admitted each sign-in and when; no code is in any diagnosis or log line"

# held DUMP CODE: how many live sign-ins with CODE the dump holds.
cat >"$WORK/held.py" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])) or []
print(sum(1 for s in d for l in ((s.get("built_in") or {}).get("live") or []) if l["code"] == sys.argv[2]))
PY
# race URL CODE N: N admits of CODE at once, straight to the API with no dry run, by the tokens
# in TOK_A and TOK_B in turn (from the environment); it says how many committed and how many
# were refused P0408, and who committed.
cat >"$WORK/race.py" <<'PY'
import json, os, sys, threading, urllib.error, urllib.request
url, code, n = sys.argv[1], sys.argv[2], int(sys.argv[3])
toks, who = [os.environ["TOK_A"], os.environ["TOK_B"]], ["owner", "rdr"]
start, res = threading.Barrier(n), [None] * n
def admit(i):
    req = urllib.request.Request(url + "/v1/sign-in/admit", data=json.dumps({"code": code}).encode(), method="POST",
                                 headers={"Authorization": "Bearer " + toks[i % 2], "Content-Type": "application/json"})
    start.wait()
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            res[i] = (r.status, r.read().decode())
    except urllib.error.HTTPError as e:
        res[i] = (e.code, e.read().decode())
    except Exception as e:
        res[i] = (0, type(e).__name__)
ts = [threading.Thread(target=admit, args=(i,)) for i in range(n)]
for t in ts:
    t.start()
for t in ts:
    t.join()
ok = [who[i % 2] for i in range(n) if res[i][0] == 200]
held = [i for i in range(n) if res[i][0] == 409 and "error[P0408]" in res[i][1]]
print("committed %d, refused P0408 %d, other %d (committed by %s)" % (len(ok), len(held), n - len(ok) - len(held), ", ".join(ok) or "nobody"))
PY

step "9. A code a live sign-in holds: refused a second admit, by anyone, at plan and in the turn"
TOKEN_rdr=$("$BIN" token add --file "$TOK" --person rdr --role reader | tail -1)
[ -n "$TOKEN_rdr" ] || fail "token add printed no token"
i=0
until as rdr any status --field last && [ "$CODE" = 0 ]; do
	i=$((i + 1))
	[ $i -gt 50 ] && fail "the reader's token was not taken in 5 s: $OUT"
	sleep 0.1
done
# The owner holds 64 live sign-ins since step 6: two are ended, for room.
nx 0 sign-in list
for id in $(say "$OUT" | grep 'live, ends' | grep -v "$ID1" | head -2 | cut -d' ' -f1); do
	nx 0 sign-in end "$id"
done
C9=$(code)
admit owner "$C9"
sent "$C9" yes 1
sleep 1.5
last
B9=$LAST
# The finding: a reader on the root admits the code the owner's browser holds.
as rdr 2 sign-in admit "$C9" --yes
need "error[P0408]" "a reader's admit of the owner's code"
need "this code is already admitted" "the refusal"
need "load the sign-in page again for a new code" "the refusal"
lacks "owner" "the refusal"
lacks "$C9" "the refusal"
show P0408
# Refused at plan: by the dry run admit sends before its question.
nx 2 sign-in admit "$C9" </dev/null
need "error[P0408]" "the owner's second admit of their own code"
lacks "admit the browser that shows this code" "the refusal, which comes before the question,"
lacks "$C9" "the refusal"
last
[ "$LAST" = "$B9" ] || fail "a refused admit moved the index from $B9 to $LAST"
N=$(python3 -I "$WORK/held.py" "$SENT" "$C9")
[ "$N" = 1 ] || fail "fake-a is sent $N sign-ins with the code, not 1"
say "    at plan: the reader's admit of the owner's code, and the owner's second, are refused; the refusal names nobody and not the code; the index stays $B9; fake-a is sent one sign-in with it"
C10=$(code)
OUT=$(TOK_A=$TOKEN_owner TOK_B=$TOKEN_rdr python3 -I "$WORK/race.py" "$URL" "$C10" 6) || fail "the admits at once: $OUT"
need "committed 1, refused P0408 5, other 0" "six admits of one code at once"
sent "$C10" yes 1
N=$(python3 -I "$WORK/held.py" "$SENT" "$C10")
[ "$N" = 1 ] || fail "fake-a is sent $N sign-ins with one code, not 1"
say "    in the turn: six admits of one code at once, straight to the API with no dry run, three by the owner and three by the reader: $OUT; fake-a is sent one sign-in with it"
say "PASS 7.9 a code a live sign-in holds is refused a second admit, and of two at once one commits"

# snap SIGN-INS GATEWAYS DIR APP: the gateway's snapshot, made from what fake-b was sent (its
# members route, with its identity and members; gateway gw's built-in entry, keys and live
# sign-ins as sent), with the script's certificate for *.d.example.com, and the route's
# backend moved to the app on loopback.
cat >"$WORK/snap.py" <<'PY'
import json, sys
sis_path, gws_path, gdir, app = sys.argv[1:5]
sis = json.load(open(sis_path)) or []
gw = [g for g in json.load(open(gws_path))["gateways"] or [] if g["name"] == "gw"][0]
si = [s for s in sis if s["gateway"] == "gw" and s.get("built_in") is not None][0]
routes = [{"name": r["name"], "host": r["host"], "who": "members", "id": r["id"], "members": r.get("members") or [],
           "backends": [{"addr": "127.0.0.1:" + app, "ready": True}]} for r in gw["routes"] if r.get("who") == "members"]
print(json.dumps({"gateways": [{"name": "gw", "address": "127.0.0.1", "routes": [], "member_routes": routes}],
                  "certs": [{"names": ["*.d.example.com"], "cert_pem": open(gdir + "/gw.pem").read(), "key_pem": open(gdir + "/gw.key").read()}],
                  "sign_ins": [{"gateway": "gw", "host": si["host"], "keys": si["keys"], "signed_in_for_ms": si["signed_in_for_ms"], "built_in": si["built_in"]}]}))
PY
# nocode DUMP ID MADE LIFE SECS: wait until the dump holds sign-in ID with no code; print how
# long after MADE + LIFE seconds that was, in ms, its end and its person. Exit 2 if the dump
# holds no sign-in ID at all.
cat >"$WORK/nocode.py" <<'PY'
import datetime, json, sys, time
path, sid, made, life, secs = sys.argv[1], sys.argv[2], sys.argv[3], float(sys.argv[4]), float(sys.argv[5])
end = datetime.datetime.strptime(made, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc).timestamp() + life
start = time.time()
while True:
    try:
        ls = [l for s in (json.load(open(path)) or []) for l in ((s.get("built_in") or {}).get("live") or []) if l["id"] == sid]
    except Exception:
        ls = None
    if ls == []:
        print("not sent")
        sys.exit(2)
    if ls and ls[0]["code"] == "":
        print("%d %s %s" % (int((time.time() - end) * 1000), ls[0]["ends"], ls[0]["person_name"]))
        sys.exit(0)
    if time.time() - start > secs:
        print("timed out")
        sys.exit(1)
    time.sleep(0.01)
PY

step "10. A code's life: the sign-in is sent without it after, and a browser admitted before keeps its route"
FOR=6 # the code's life here, in seconds, through the test hook; five minutes otherwise
D_MAIN=$D
D=$WORK/second
mkdir -p "$D"
TOKEN_fake_b=$("$BIN" token add --file "$TOK" --node fake-b | tail -1)
[ -n "$TOKEN_fake_b" ] || fail "token add printed no token"
NEXTGEN_TEST_HOOKS=1 NEXTGEN_TEST_SIGN_IN_CODE_FOR=${FOR}s "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >>"$D.out" 2>>"$D.err" &
S2=$!
PIDS="$PIDS $S2"
i=0
while [ ! -f "$D/nextgen.addr" ]; do
	kill -0 "$S2" 2>/dev/null || fail "the second server exited while starting: $(tail -3 "$D.err")"
	i=$((i + 1))
	[ $i -gt 300 ] && fail "the second server not ready within 30 s"
	sleep 0.1
done
mkdir -p "$WORK/fake-b"
NEXTGEN_TEST_HOOKS=1 NEXTGEN_TOKEN="$TOKEN_fake_b" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node fake-b --dir "$WORK/fake-b" \
	--script page=listen:8080 --test-sign-ins-out "$PRIV/fake-b.json" --test-gateways-out "$PRIV/fake-b-gw.json" >>"$WORK/fake-b/log" 2>&1 &
F2=$!
PIDS="$PIDS $F2"
nx 0 apply -f "$WORK/tenant.json" --tenant root
nx 0 secret set tsig --tenant root <"$PRIV/in"
sed 's/fake-a/fake-b/' "$WORK/edge.json" >"$WORK/edge-b.json"
nx 0 apply -f "$WORK/edge-b.json" --tenant root
nx 0 apply -f "$WORK/page.json" --tenant app
inlog 10 "$WORK/fake-b/log" "members: [0-9]"
SENT=$PRIV/fake-b.json
i=0
until python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d and d[0].get("built_in") is not None and d[0].get("keys") else 1)' "$SENT" 2>/dev/null; do
	i=$((i + 1))
	[ $i -gt 100 ] && fail "fake-b was sent no built-in sign-in with keys for gateway gw in 10 s"
	sleep 0.1
done
G=$PRIV/gw # the certificate, the browser's jar and the pages it was shown; removed at exit
mkdir -p "$G"
openssl ecparam -name prime256v1 -genkey -noout -out "$G/ca.key" 2>/dev/null
openssl req -x509 -new -key "$G/ca.key" -subj "/CN=first-admit test root" -days 2 -out "$G/ca.pem" 2>/dev/null
openssl ecparam -name prime256v1 -genkey -noout -out "$G/gw.key" 2>/dev/null
openssl req -new -key "$G/gw.key" -subj "/CN=*.d.example.com" -out "$G/gw.csr" 2>/dev/null
printf 'subjectAltName=DNS:*.d.example.com\n' >"$G/gw.ext"
openssl x509 -req -in "$G/gw.csr" -CA "$G/ca.pem" -CAkey "$G/ca.key" -CAcreateserial -days 2 -extfile "$G/gw.ext" -out "$G/gw.pem" 2>/dev/null || fail "openssl"
GWS=$((30000 + RANDOM % 10000))
APP=$((GWS + 1))
"$BIN" debug oidc-echo --listen 127.0.0.1:$APP --name page >"$WORK/app.log" 2>&1 &
APID=$!
PIDS="$PIDS $APID"
python3 -I "$WORK/snap.py" "$SENT" "$PRIV/fake-b-gw.json" "$G" "$APP" >"$PRIV/snap.json" || fail "the gateway's snapshot"
: >"$WORK/gw.log"
NEXTGEN_TEST_HOOKS=1 "$BIN" gateway --test-snapshot "$PRIV/snap.json" --test-https $GWS --test-http $((GWS + 2)) >>"$WORK/gw.log" 2>&1 &
GPID=$!
PIDS="$PIDS $GPID"
CT=(--connect-to "page.d.example.com:443:127.0.0.1:$GWS" --connect-to "sign-in.d.example.com:443:127.0.0.1:$GWS")
cu() { curl -sS --max-time 10 --cacert "$G/ca.pem" "${CT[@]}" "$@"; }
i=0
until cu -o /dev/null "https://sign-in.d.example.com/" 2>/dev/null; do
	i=$((i + 1))
	[ $i -gt 50 ] && fail "the gateway did not start: $(tail -3 "$WORK/gw.log")"
	sleep 0.1
done
# relay: what fake-b was last sent, to the gateway, as its agent would; wait until it is loaded.
relay() {
	local n i
	python3 -I "$WORK/snap.py" "$SENT" "$PRIV/fake-b-gw.json" "$G" "$APP" >"$PRIV/snap.tmp" || fail "the gateway's snapshot"
	n=$(grep -c 'loaded:' "$WORK/gw.log")
	mv "$PRIV/snap.tmp" "$PRIV/snap.json"
	for i in $(seq 50); do
		[ "$(grep -c 'loaded:' "$WORK/gw.log")" -gt "$n" ] && return 0
		sleep 0.1
	done
	fail "the gateway did not load the snapshot: $(tail -3 "$WORK/gw.log")"
}
# hop URL: one page load with the browser's jar; HC is its status, LOC its Location.
J=$G/jar
: >"$J"
hop() {
	HC=$(cu -o "$G/body" -D "$G/head" -w '%{http_code}' -b "$J" -c "$J" -H 'Accept: text/html' -H 'Sec-Fetch-Mode: navigate' "$1" 2>>"$WORK/curl.err") || true
	LOC=$(tr -d '\r' <"$G/head" | awk 'tolower($1)=="location:"{print $2}' | tail -1)
}
hop "https://page.d.example.com/"
[ "$HC" = 302 ] || fail "a page load at the route got $HC, not a redirect to the code page"
CODEURL=$LOC
hop "$CODEURL"
CB=$(sed -n 's/.*<strong id="code">\([A-Z0-9]*\)<\/strong>.*/\1/p' "$G/body" | head -1)
[ ${#CB} = 8 ] || fail "the code page answered $HC with no code"
admit owner "$CB"
ID10=$ID
ENDS10=$(say "$OUT" | sed -n 's/^admitted: .*, until \([^,]*\), on .*/\1/p')
sent "$CB" yes 1
relay
HOPS=""
u=$CODEURL
for i in 1 2 3 4 5 6; do
	hop "$u"
	HOPS="$HOPS $HC:$(say "$u" | sed 's|https://\([^/]*\).*|\1|')"
	case $HC in 302 | 303) u=$LOC ;; *) break ;; esac
done
[ "$HC" = 200 ] || fail "the admitted browser got$HOPS"
grep -qi '^X-Nextgen-User: owner' "$G/body" || fail "the app was not told the person: $(head -5 "$G/body")"
say "    the browser at the route: code page, admitted with the code it showed, then$HOPS; the app is told owner"
nx 0 sign-in list
MADE=$(say "$OUT" | grep "$ID10" | sed -n 's/.* made \([^ ]*\) .*/\1/p')
[ -n "$MADE" ] || fail "sign-in list has no made time for $ID10: $OUT"
GOT=$(python3 -I "$WORK/nocode.py" "$SENT" "$ID10" "$MADE" "$FOR" $((FOR + 10))) || fail "sign-in $ID10, made $MADE: $GOT in what fake-b was last sent, $((FOR + 10)) s on"
set -- $GOT
AFTER=$1
[ "$AFTER" -ge -200 ] && [ "$AFTER" -le 1000 ] || fail "fake-b was sent the sign-in without its code $AFTER ms after its code's end ($MADE + $FOR s), not within a second"
[ "$2" = "$ENDS10" ] || fail "the sign-in is sent with end $2, not $ENDS10"
[ "$3" = owner ] || fail "the sign-in is sent for $3, not owner"
say "    $FOR s after its made time ($MADE): fake-b is sent sign-in $ID10, for $3, until $2, with no code, $AFTER ms after the code's end (the controller's due; the sessions' own resend would take up to 5 s)"
relay
hop "https://page.d.example.com/"
[ "$HC" = 200 ] || fail "the browser admitted before got $HC at the route once its sign-in came without its code"
grep -qi '^X-Nextgen-User: owner' "$G/body" || fail "the app was not told the person: $(head -5 "$G/body")"
say "    the gateway, sent the sign-in with no code: the browser's route cookie, taken before, still gets 200, and the app is told owner"
say "PASS 7.10 five minutes after the admit the node is sent the sign-in without its code"
# Release 11, slice B: the code's end is computed from made, so a sign-in whose life is
# shortened, and still longer than its code's, keeps its due. Before, the due was computed from
# ends less the full lifetime, fell before made and was skipped, and the code went only at the
# sessions' own resend, up to 5 s later.
LIFE=$((FOR + 14))
C10=$(code)
admit owner "$C10" --test-lifetime ${LIFE}s
ID10S=$ID
ENDS10S=$(say "$OUT" | sed -n 's/^admitted: .*, until \([^,]*\), on .*/\1/p')
sent "$C10" yes 1
nx 0 sign-in list
MADE=$(say "$OUT" | grep "$ID10S" | sed -n 's/.* made \([^ ]*\) .*/\1/p')
[ -n "$MADE" ] || fail "sign-in list has no made time for $ID10S: $OUT"
GOT=$(python3 -I "$WORK/nocode.py" "$SENT" "$ID10S" "$MADE" "$FOR" $((FOR + 10))) || fail "sign-in $ID10S, made $MADE, life $LIFE s: $GOT in what fake-b was last sent, $((FOR + 10)) s on"
set -- $GOT
AFTER=$1
[ "$AFTER" -ge -200 ] && [ "$AFTER" -le 1000 ] || fail "the sign-in with a life of $LIFE s was sent without its code $AFTER ms after its code's end ($MADE + $FOR s), not within a second"
[ "$2" = "$ENDS10S" ] || fail "the sign-in with a life of $LIFE s is sent with end $2, not $ENDS10S"
say "    a sign-in admitted with a life of $LIFE s: fake-b is sent it until $2, with no code $AFTER ms after its code's end ($MADE + $FOR s)"
kill "$GPID" "$APID" "$F2" "$S2" 2>/dev/null
D=$D_MAIN
SENT=$PRIV/fake-a.json
say "PASS a sign-in with a shortened life stops sending its code at the code's end (life $LIFE s, code $FOR s: the code gone $AFTER ms after its end)"

step "11. A tenant admin's plan of a members route: nobody above the tenant by name"
printf '{"changes":[
	{"op":"put","kind":"route","name":"page2","fields":{"host":"page2.d.example.com","to":"page","port":8080,"gateway":"gw"}}]}' >"$WORK/page2.json"
as carol 0 plan -f "$WORK/page2.json" --tenant app
need "on tenant root/app or a tenant above it; today 3: carol and 2 people with a grant above this tenant" "the tenant admin's plan"
ALL=$OUT
OUT=$(say "$ALL" | grep -A2 'who: members')
lacks "owner" "the tenant admin's plan's members lines"
lacks "rdr" "the tenant admin's plan's members lines"
OUT=$ALL
show 'who: members'
nx 0 plan -f "$WORK/page2.json" --tenant app
need "on tenant root/app or a tenant above it; today 3: carol, owner, rdr" "the owner's plan"
show 'who: members'
say "PASS 7.11 a tenant admin's plan of a members route names no person above the tenant and counts them"

say ""
say "first-admit: every step passed"
rm -rf "$WORK"
