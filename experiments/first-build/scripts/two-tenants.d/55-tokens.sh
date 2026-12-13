#!/usr/bin/env bash
# Slice C2 of plans/two-tenants.md: a person's or agent's token expires, token list, and
# token remove --hash removes one line (decision 9); and G1.3, which waited for the role
# reader in release 10: a's reader reads a and is refused every write and every secret
# command. Sourced by scripts/two-tenants.sh after its setup (see its header), or run alone,
# when it makes a fresh store, tenants a and b, the owner's token and one fake node the same
# way:
#
#   scripts/two-tenants.d/55-tokens.sh
#   NEXTGEN=/path/to/nextgen scripts/two-tenants.d/55-tokens.sh   # a prebuilt binary
#
# It claims no row of the table: expiry, the list and the reader are about the credential,
# not about one tenant reaching the other.
#
# fake: c2-log=print:1s
#
# Every object it makes is named c2-*. It adds people of its own, each with a line on a: cid
# (admin, --expires 3s), pia (admin, two lines), rae (reader) and old8 (a hand-written line
# on the root, as release 8 wrote it, with no expires). It removes one of pia's lines; no
# other file's token is touched.
#
# What it relies on from nextgen:
#   - token add --expires D (Ns, Nm, Nh, Nd or never) writes "expires" on the line; token
#     list --file F prints a header "HASH TYPE ACTOR TENANT ROLES ADDED EXPIRES" and a row for
#     each line, its HASH the first 8 hex digits of the token's SHA-256, EXPIRES a time to the
#     millisecond in UTC (with " (expired)" once past) or "never";
#   - a request with an expired token is refused "error[A0100] the token's line for ACTOR
#     expired at TIME", TIME as token list shows it;
#   - token remove --file F --hash PREFIX removes the one line whose SHA-256 starts so;
#   - a request with a token whose line is gone is refused "error[A0100] this control plane's
#     token file holds no line for the token that was sent";
#   - every refusal of the grant check prints "error[A0101]".
# It needs perl or GNU date for millisecond times, and shasum or sha256sum.

C2_ALONE=0
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
	# Alone: the frame's setup, cut to what this file uses (scripts/two-tenants.sh).
	C2_ALONE=1
	set -u
	ROOT=$(cd "$(dirname "$0")/../.." && pwd)
	TMPROOT=${TMPDIR:-/tmp}
	WORK=$(mktemp -d "${TMPROOT%/}/two-tenants-c2.XXXXXX")
	BIN=${NEXTGEN:-$WORK/nextgen}
	D=$WORK/main TOK=$WORK/tokens NODE=fake-a
	STEP=setup PID="" NPID="" PASSED=0 C2_OK=0 OUT="" CODE=0
	BGPIDS=$WORK/bgpids
	: >"$BGPIDS"
	say() { printf '%s\n' "$*"; }
	step() { STEP=$1; say ""; say "== $1"; }
	fail() {
		say "FAIL in step \"$STEP\": $*" >&2
		[ -s "${NEXTGEN_READ_CHECK:-}" ] && say "a read the check reports: $(cat "$NEXTGEN_READ_CHECK")" >&2
		say "work directory kept: $WORK" >&2
		kill -TERM $$ 2>/dev/null
		exit 1
	}
	trap 'exit 1' TERM
	export NEXTGEN_READ_CHECK=$WORK/read-check
	cleanup() {
		local p
		for p in $(cat "$BGPIDS" 2>/dev/null) $NPID $PID; do kill -9 "$p" 2>/dev/null; done
		wait 2>/dev/null
		[ "$C2_OK" = 1 ] && rm -rf "$WORK"
	}
	trap cleanup EXIT
	bgpid() { say "$1" >>"$BGPIDS"; }
	pass() {
		local id=$1
		shift
		PASSED=$((PASSED + 1))
		say "PASS $id $*"
	}
	as() {
		local tok=$1 want=$2
		shift 2
		OUT=$(NEXTGEN_TOKEN=$tok "$BIN" "$@" --dir "$D" 2>&1)
		CODE=$?
		[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
	}
	nx() {
		local want=$1
		shift
		as "$TOKEN_root" "$want" "$@"
	}
	has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
	need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
	lacks() { has "$1" && fail "${2:-output} holds \"$1\": $OUT"; return 0; }
	put_json() { printf '%s\n' "$2" >"$WORK/$1.json"; say "$WORK/$1.json"; }
	index() {
		local o
		o=$(NEXTGEN_TOKEN=$TOKEN_root "$BIN" status --field last --dir "$D" 2>&1) || fail "status --field last: $o"
		say "$o"
	}
	if [ -z "${NEXTGEN:-}" ]; then
		(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
		go version
	fi
	say "running on $(uname -s) $(uname -m), alone: one fake node"
	TOKEN_root=$("$BIN" token add --file "$TOK" --person owner --role admin --expires never | tail -1)
	TOKEN_node=$("$BIN" token add --file "$TOK" --node "$NODE" | tail -1)
	[ -n "$TOKEN_root" ] && [ -n "$TOKEN_node" ] || fail "token add printed no token"
	mkdir -p "$D" "$WORK/node"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --time-scale 10 >>"$D.out" 2>>"$D.err" &
	PID=$!
	i=0
	until [ -f "$D/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "server not ready: $(tail -3 "$D.err")"
		sleep 0.1
	done
	ADDR=$(cat "$D/nextgen.addr")
	NEXTGEN_TOKEN="$TOKEN_node" "$BIN" fake run --server "http://$ADDR" --node "$NODE" --dir "$WORK/node" \
		--script "$(sed -n 's/^# fake: *//p' "$0" | paste -sd, -)" --time-scale 10 >>"$WORK/node.out" 2>&1 &
	NPID=$!
	put_json tenants '{"changes":[{"op":"put","kind":"tenant","name":"a","fields":{"description":"made by scripts/two-tenants.d/55-tokens.sh"}},{"op":"put","kind":"tenant","name":"b","fields":{"description":"made by scripts/two-tenants.d/55-tokens.sh"}}]}' >/dev/null
	nx 0 apply -f "$WORK/tenants.json" --tenant root
	need committed "the tenants"
	say "server at $ADDR; tenants a and b; owner on the root; fake node $NODE"
fi

now_ms() {
	local t
	t=$(date +%s%3N 2>/dev/null)
	case $t in *[!0-9]* | "") perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000' ;; *) say "$t" ;; esac
}
sha() { printf '%s' "$1" | { shasum -a 256 2>/dev/null || sha256sum; } | cut -c1-64; }
# c2tok ARGS...: token add with ARGS; the token in TK, the actor's identity in AID.
c2tok() {
	local o
	o=$("$BIN" token add --file "$TOK" "$@") || fail "token add $*: $o"
	TK=$(say "$o" | tail -1)
	AID=$(say "$o" | sed -n 's/.*, actor \([0-9a-f-]*\), .*/\1/p' | head -1)
	[ -n "$TK" ] && [ -n "$AID" ] || fail "token add $* printed no token or actor: $o"
}
# reads TOKEN: until TOKEN lists workloads in a, that is until enrolment has written its grant.
reads() {
	local end=$((SECONDS + 20))
	until as "$1" any list workload --tenant a && [ "$CODE" = 0 ]; do
		[ "$SECONDS" -ge "$end" ] && fail "the token reads nothing of a after 20 s: $OUT"
		sleep 0.1
	done
}
# row HASH8: the line of token list for that hash, in OUT before; in ROW after.
row() {
	OUT=$("$BIN" token list --file "$TOK" 2>&1) || fail "token list: $OUT"
	ROW=$(say "$OUT" | grep "^$1 ")
	[ -n "$ROW" ] || fail "token list has no row $1: $OUT"
}

step "C2 setup: c2-log in a, printing"
put_json c2-log '{"changes":[{"op":"put","kind":"workload","name":"c2-log","fields":{"image":"docker.io/library/busybox:1.37"}}]}' >/dev/null
nx 0 apply -f "$WORK/c2-log.json" --tenant a
need committed "c2-log"
end=$((SECONDS + 60))
until nx any logs workload c2-log --tenant a --tail 2 && has "line "; do
	[ "$SECONDS" -ge "$end" ] && fail "c2-log printed no line in 60 s: $OUT"
	sleep 0.5
done
say "c2-log runs on $NODE and prints"

step "C2.1 and C2.2 a token that expires in 3 s, and a follow opened with it"
T0=$(now_ms)
c2tok --person cid --role admin --tenant a --expires 3s
T1=$(now_ms)
CID=$TK CID_ID=$AID
H=$(sha "$CID")
row "${H:0:8}"
EXP=$(say "$ROW" | awk '{print $7}')
case $ROW in *" cid "*" root/a "*" admin "*) ;; *) fail "cid's row: $ROW" ;; esac
reads "$CID"
as "$CID" 0 get workload c2-log --tenant a
need "c2-log" "cid's get before the expiry"
NEXTGEN_TOKEN=$CID "$BIN" logs workload c2-log --tenant a --follow --dir "$D" >"$WORK/c2-f.out" 2>"$WORK/c2-f.err" &
FPID=$!
bgpid $FPID
end=$((SECONDS + 10))
until grep -q "^line " "$WORK/c2-f.out"; do
	kill -0 $FPID 2>/dev/null || fail "cid's follow ended before printing a line: $(cat "$WORK/c2-f.err")"
	[ "$SECONDS" -ge "$end" ] && fail "cid's follow printed no line in 10 s: $(cat "$WORK/c2-f.err")"
	sleep 0.05
done
T2=$(now_ms)
[ $((T2 - T0)) -lt 3000 ] || fail "the token was not shown working before it expired: its first line came $((T2 - T0)) ms after token add (the run is too slow; run again)"
say "cid's token (line ${H:0:8}, expires $EXP) gets c2-log and follows its output, $((T2 - T0)) ms after token add"
while kill -0 $FPID 2>/dev/null; do
	[ $(($(now_ms) - T0)) -gt 15000 ] && fail "cid's follow still open 15 s after token add: $(tail -3 "$WORK/c2-f.err")"
	sleep 0.05
done
TF=$(now_ms)
wait $FPID 2>/dev/null
FC=$?
# The expiry lies between T0+3000 and T1+3000: the follow ended after the expiry when TF is
# past T1+3000, and within 2000 ms of it when TF-T0-3000 is at most 2000.
[ "$TF" -ge $((T1 + 3000)) ] || fail "cid's follow ended before the expiry: $((TF - T1 - 3000)) ms: $(cat "$WORK/c2-f.err")"
LATE=$((TF - T0 - 3000))
[ "$LATE" -le 2000 ] || fail "cid's follow ended $LATE ms after the expiry, more than 2000"
say "the follow ended at most $LATE ms after the expiry (exit $FC; its last line: $(tail -1 "$WORK/c2-f.err" | cut -c1-140))"
as "$CID" any get workload c2-log --tenant a
[ "$CODE" != 0 ] || fail "cid's get after the expiry was answered: $OUT"
need "error[A0100] the token's line for cid expired at $EXP" "cid's get after the expiry"
lacks "c2-log" "cid's refused get"
say "  $(say "$OUT" | head -1)"
as "$CID" any apply -f "$WORK/c2-log.json" --tenant a
need "expired at $EXP" "cid's apply after the expiry"
# Decision 5: the grant goes and the actor stays.
end=$((SECONDS + 10))
until nx 0 list grant --tenant root && ! say "$OUT" | grep "$CID_ID" | grep -qv " retired$"; do
	[ "$SECONDS" -ge "$end" ] && fail "cid's grant is still there 10 s after the expiry: $OUT"
	sleep 0.2
done
nx 0 get actor "$CID_ID" --tenant root
lacks "retired" "cid's actor"
say "enrolment took cid's grant away; cid's actor $CID_ID is still live"
pass C2.1 "a token made with --expires 3s works, then is refused with the time it expired"
pass C2.2 "a follow of output opened with it ends within two seconds of the expiry"

step "C2.3 token list"
c2tok --person pia --role admin --tenant a
PIA1=$TK PIA_ID=$AID
c2tok --person pia --role admin --tenant a
PIA2=$TK
[ "$AID" = "$PIA_ID" ] || fail "pia's two lines are two actors: $PIA_ID and $AID"
c2tok --person rae --role reader --tenant a
RAE=$TK
OUT=$("$BIN" token list --file "$TOK" 2>&1) || fail "token list: $OUT"
LIST=$OUT
say "$LIST" | head -1 | grep -q '^HASH  *TYPE  *ACTOR  *TENANT  *ROLES  *ADDED  *EXPIRES$' || fail "token list's header: $(say "$LIST" | head -1)"
H1=$(sha "$PIA1") H2=$(sha "$PIA2")
for h in "$H1" "$H2"; do
	R=$(say "$LIST" | grep "^${h:0:8} ")
	set -- $R
	[ "$2 $3 $4 $5" = "person pia root/a admin" ] || fail "pia's row ${h:0:8}: $R"
	case $6 in 20[0-9][0-9]-*Z) ;; *) fail "pia's row ${h:0:8} has no added time: $R" ;; esac
	case $7 in 20[0-9][0-9]-*Z) ;; *) fail "pia's row ${h:0:8} has no expiry: $R" ;; esac
done
say "$LIST" | grep -q "^$(sha "$RAE" | cut -c1-8)  *person  *rae  *root/a  *reader " || fail "rae's row: $LIST"
say "$LIST" | grep -q "^${H:0:8}  *person  *cid  *root/a  *admin .* (expired)$" || fail "cid's row is not marked expired: $LIST"
say "$LIST" | grep -q "  *node  *$NODE  *root  *node  .*  never$" || fail "the node's row does not say never: $LIST"
for t in "$TOKEN_root" "$CID" "$PIA1" "$PIA2" "$RAE"; do
	case $LIST in *"$t"*) fail "token list prints a token" ;; esac
done
for h in $(sed -n 's/.*"sha256":"\([0-9a-f]*\)".*/\1/p' "$TOK"); do
	case $LIST in *"$h"*) fail "token list prints a whole SHA-256: $h" ;; esac
done
say "$LIST" | sed 's/^/  /'
pass C2.3 "token list shows actor, tenant, role, added and expires, and no token"

step "C2.4 token remove --hash: one of pia's two lines"
reads "$PIA1"
reads "$PIA2"
N0=$(grep -c . "$TOK")
OUT=$("$BIN" token remove --file "$TOK" --hash "${H1:0:8}" 2>&1) || fail "token remove --hash ${H1:0:8}: $OUT"
need "removed the line ${H1:0:8} of person pia" "token remove --hash"
[ "$(grep -c . "$TOK")" = $((N0 - 1)) ] || fail "the token file had $N0 lines and has $(grep -c . "$TOK")"
grep -q "\"$H2\"" "$TOK" || fail "pia's other line went too"
end=$((SECONDS + 5))
until as "$PIA1" any list workload --tenant a && [ "$CODE" != 0 ]; do
	[ "$SECONDS" -ge "$end" ] && fail "pia's removed token still reads 5 s after token remove: $OUT"
	sleep 0.1
done
need "error[A0100] this control plane's token file holds no line for the token that was sent" "pia's removed token"
as "$PIA2" 0 get workload c2-log --tenant a
need "c2-log" "pia's other token"
put_json c2-pia '{"changes":[{"op":"put","kind":"workload","name":"c2-pia","fields":{"image":"docker.io/library/busybox:1.37"}}]}' >/dev/null
as "$PIA2" 0 plan -f "$WORK/c2-pia.json" --tenant a
OUT=$("$BIN" token remove --file "$TOK" --hash "${H2:0:4}" 2>&1) && fail "token remove --hash with 4 digits removed something: $OUT"
grep -q "\"$H2\"" "$TOK" || fail "token remove --hash with 4 digits removed pia's other line"
nx 0 get actor "$PIA_ID" --tenant root
lacks "retired" "pia's actor"
say "pia's line ${H1:0:8} is gone and its token refused; ${H2:0:8} still reads and plans in a, as the same live actor"
pass C2.4 "token remove --hash removes one of a person's two lines; the other still works"

step "C2.5 a line as release 8 wrote it, with no expires"
OLD=c2-old8-$(sha "$WORK$RANDOM" | cut -c1-24)
OLD_ID=$("$BIN" id)
printf '{"sha256":"%s","id":"%s","type":"person","name":"old8","roles":["admin"],"added":"%s"}\n' \
	"$(sha "$OLD")" "$OLD_ID" "$(date -u +%Y-%m-%dT%H:%M:%S.000000000Z)" >>"$TOK"
end=$((SECONDS + 20))
until as "$OLD" any get workload c2-log --tenant a && [ "$CODE" = 0 ]; do
	[ "$SECONDS" -ge "$end" ] && fail "the release 8 line's token reads nothing after 20 s: $OUT"
	sleep 0.2
done
grep -q "tokens:.*does not read" "$D.out" && fail "the server says the token file does not read: $(grep 'tokens:' "$D.out" | tail -1)"
row "$(sha "$OLD" | cut -c1-8)"
case $ROW in *" old8 "*" never") ;; *) fail "old8's row does not say never: $ROW" ;; esac
say "a hand-written line with release 8's fields (sha256, id, type, name, roles, added) loads; its token reads; token list: $ROW"
pass C2.5 "a token file from release 8, with no expires, still loads"

step "G1.3 a's reader"
reads "$RAE"
as "$RAE" 0 get workload c2-log --tenant a
need "c2-log" "rae's get"
as "$RAE" 0 get workload c2-log --tenant a --field id
as "$RAE" 0 history --id "$OUT"
need "by owner, live" "rae's history of c2-log"
as "$RAE" 0 logs workload c2-log --tenant a --tail 1
need "line " "rae's logs of c2-log"
say "rae gets c2-log, reads its history and its output"
printf 'c2-value' >"$WORK/c2-value"
NEXTGEN_TOKEN=$TOKEN_root "$BIN" secret set c2-key --tenant a --dir "$D" <"$WORK/c2-value" >"$WORK/c2-key.out" 2>&1 || fail "the owner's secret set c2-key in a: $(cat "$WORK/c2-key.out")"
printf 'C2=1\n' >"$WORK/c2-env"
I0=$(index_still)
N=0
while IFS= read -r op; do
	[ -n "$op" ] || continue
	as "$RAE" any $op --tenant a <"$WORK/c2-value"
	[ "$CODE" != 0 ] || fail "rae's $op in a was answered: $OUT"
	need "error[A0101]" "rae's $op in a"
	lacks "c2-value" "rae's $op in a"
	N=$((N + 1))
	say "  $op: $(say "$OUT" | grep -m1 'error\[A0101\]' | cut -c1-130)"
done <<EOF
plan -f $WORK/c2-pia.json
apply -f $WORK/c2-pia.json
approve -f $WORK/c2-pia.json
delete workload c2-log
secret set c2-new
secret set c2-key --stage
secret generate c2-gen
secret import c2-imp --env-file $WORK/c2-env
secret unset c2-key value
secret roll c2-key
secret destroy c2-key --version 1
secret adopt
secret show c2-key
secret list
secret reveal c2-key
EOF
[ "$(index)" = "$I0" ] || fail "rae's refused commands moved the index from $I0 to $(index)"
say "rae is refused $N commands, each A0101, and the store's index stays at $I0"
pass G1.3 "a's reader reads a and is refused every write and every secret command"

if [ "$C2_ALONE" = 1 ]; then
	[ -s "$NEXTGEN_READ_CHECK" ] && fail "a controller read what it does not declare: $(cat "$NEXTGEN_READ_CHECK")"
	kill -0 "$PID" 2>/dev/null || fail "the server is gone: $(tail -3 "$D.err")"
	C2_OK=1
	say ""
	say "55-tokens.sh alone: $PASSED of 6 passed"
fi
