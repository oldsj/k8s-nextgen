#!/usr/bin/env bash
# whatif3-cases.sh: an independent check's attacks on `what-if volume NAME missing --tenant T`
# (plans/what-if.md, W3). Laptop only, two fake nodes, loopback. It prints what it sees; the
# reader judges. It does not stop at the first surprise: each case says OBSERVED or ODD.
#
#   NEXTGEN=/path/to/nextgen verify/attack/whatif3-cases.sh
#   ASK=0 ...   # the quiet case (Q) without the asks, for comparison
#
# Cases: A two workloads on one volume; B a workload in a crash loop; C a done job; D a volume
# fixed on a node with no session, then the named command while it has none; E a volume told
# new; F who may ask and the names; Q 200 asks while applies commit and a node reconnects.
set -u
BIN=${NEXTGEN:?set NEXTGEN to the binary}
ASK=${ASK:-1}
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/wi3.XXXXXX")
D=$WORK/main TOK=$WORK/tokens SCALE=10
PID="" APID="" BPID="" ALOOP=""
say() { printf '%s\n' "$*"; }
cleanup() { for p in $ALOOP $APID $BPID $PID; do kill -9 "$p" 2>/dev/null; done; wait 2>/dev/null; }
trap cleanup EXIT
OUT="" CODE=0
run() { OUT=$("$@" 2>&1); CODE=$?; }
nx() { run env NEXTGEN_TOKEN="$TOKEN_owner" "$BIN" "$@" --dir "$D"; }
vf() { nx view workload "$1" --tenant "${3:-wi}" --field "$2"; say "$OUT"; }
waitv() { local end=$((SECONDS + $1)); while [ "$(vf "$2" "$3")" != "$4" ]; do [ $SECONDS -ge $end ] && { say "TIMEOUT $2 $3 != $4 ($(vf "$2" "$3"))"; return 1; }; sleep 0.2; done; }
at() { nx apply -f "$1" --tenant "${2:-wi}"; say "  apply $(basename "$1"): exit $CODE $(say "$OUT" | tail -1 | cut -c1-200)"; }
last() { nx status --field last; say "$OUT"; }

TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_a=$("$BIN" token add --file "$TOK" --node a | tail -1)
TOKEN_b=$("$BIN" token add --file "$TOK" --node b | tail -1)
mkdir -p "$D" "$WORK/a" "$WORK/b"
NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --time-scale "$SCALE" --progress-deadline 20s >>"$D.out" 2>>"$D.err" &
PID=$!
until [ -f "$D/nextgen.addr" ]; do sleep 0.1; done
URL="http://$(cat "$D/nextgen.addr")"
SCRIPT="cr=exit:1,jb=exit:0"
fakenode() {
	local n=$1 tok
	shift
	[ "$n" = a ] && tok=$TOKEN_a || tok=$TOKEN_b
	"$BIN" fake run --server "$URL" --node "$n" --token "$tok" --dir "$WORK/$n" --script "$SCRIPT" --time-scale "$SCALE" "$@" >>"$WORK/$n.log" 2>&1 &
	if [ "$n" = a ]; then APID=$!; else BPID=$!; fi
}
session() { local end=$((SECONDS + 20)); until nx node "$1" --field session && [ "$CODE" = 0 ] && [ -n "$OUT" ]; do [ $SECONDS -ge $end ] && { say "no session $1"; return 1; }; sleep 0.1; done; }
fakenode a
fakenode b
session a
session b
IMG=docker.io/library/busybox:1.37
for t in wi wj; do
	printf '{"changes":[{"op":"put","kind":"tenant","name":"%s","fields":{"description":"attack"}}]}' "$t" >"$WORK/t-$t.json"
	at "$WORK/t-$t.json" root
done
vol() { printf '{"op":"put","kind":"volume","name":"%s","fields":{"class":"pinned","size":"64Mi"}}' "$1"; }
wl() { printf '{"op":"put","kind":"workload","name":"%s","fields":{"image":"%s","mounts":[{"volume":"%s","path":"/data"}]%s}}' "$1" "$IMG" "$2" "${3:-}"; }
printf '{"changes":[%s,%s,%s,%s,%s,%s,%s,%s,{"op":"put","kind":"workload","name":"w1","fields":{"image":"%s"}}]}' \
	"$(vol db)" "$(vol cv)" "$(vol jv)" "$(vol ev)" "$(wl pg db)" "$(wl cr cv)" "$(wl jb jv ',"lifecycle":"job"')" "$(wl ew ev)" "$IMG" >"$WORK/up.json"
at "$WORK/up.json"
waitv 60 pg ready ready
waitv 60 ew ready ready
waitv 60 jb instance.state done
ask() { nx what-if volume "$1" missing --tenant "${2:-wi}"; }
volfile() { nx get volume "$1" --tenant wi --field id; say "$WORK/a/volumes/$OUT"; }

say ""
say "== A: two workloads on one volume"
printf '{"changes":[%s]}' "$(wl pg2 db)" >"$WORK/pg2.json"
at "$WORK/pg2.json"
printf '{"changes":[%s]}' "$(wl other db)" >"$WORK/wjdb.json"
at "$WORK/wjdb.json" wj

say ""
say "== B: a workload in a crash loop (exit 1 at each start)"
end=$((SECONDS + 60))
while [ "$(vf cr instance.failures)" -lt 2 ] && [ $SECONDS -lt $end ]; do sleep 0.2; done
say "  cr failures $(vf cr instance.failures), state $(vf cr instance.state)"
nx get volume cv --tenant wi
say "  told: $(ask cv; say "$OUT" | grep -E 'contents (existing|new)' | head -1)"
got="" tries=0
while [ $tries -lt 200 ]; do
	ask cv
	if say "$OUT" | grep -q '^  backoff   cr/0'; then got=$OUT; break; fi
	tries=$((tries + 1))
	sleep 0.05
done
if [ -z "$got" ]; then
	say "  ODD: in $tries asks cr was never placed when asked; last answer:"
	say "$OUT" | sed -n '1,/^outcomes/p' | sed 's/^/    /'
else
	say "  answer while cr was placed (ask $tries):"
	say "$got" | sed -n '1,/^unchanged/p' | sed 's/^/    /' | cut -c1-300
	F=$(vf cr instance.failures) G=$(vf cr instance.generation)
	say "  cr then: generation $G failures $F state $(vf cr instance.state)"
	I=$(last)
	rm -f "$(volfile cv)"
	sleep 6
	nx decisions --from "$I" --controller controller:instances
	say "  controller:instances about cr after the file went:"
	say "$OUT" | grep ' cr' | head -6 | sed 's/^/    /' | cut -c1-300
	nx decisions --from "$I" --controller controller:diagnoses
	say "  controller:diagnoses after:"
	say "$OUT" | grep ' cr' | head -6 | sed 's/^/    /' | cut -c1-300
	say "  cr now: generation $(vf cr instance.generation) failures $(vf cr instance.failures) state $(vf cr instance.state)"
fi
ask cv
say "  answer now (cr in backoff or placed):"
say "$OUT" | sed -n '1,/^unchanged/p' | sed 's/^/    /' | cut -c1-300

say ""
say "== C: a done job that mounts a volume"
ask jv
say "$OUT" | sed -n '1,/^unchanged/p' | sed 's/^/    /' | cut -c1-300
I=$(last)
rm -f "$(volfile jv)"
sleep 3
nx decisions --from "$I" --count
say "  decisions in 3 s after jv's file went: $OUT ($(nx decisions --from "$I"; say "$OUT" | grep -c ' jb'))"

say ""
say "== E: a volume told new (after volume replace --empty, node a stopped)"
kill -9 "$APID"
wait "$APID" 2>/dev/null
end=$((SECONDS + 30))
while nx node a --field session && [ -n "$OUT" ] && [ $SECONDS -lt $end ]; do sleep 0.2; done
say "  node a session now: \"$OUT\""
say ""
say "== D: volume db, fixed on a, which has no session"
ask db
say "$OUT" | sed 's/^/    /' | cut -c1-400
say "  pg now: $(vf pg instance.state) on $(vf pg instance.node) gen $(vf pg instance.generation) failures $(vf pg instance.failures)"
DBF=$(volfile db)
say "  db's file on a exists: $([ -e "$DBF" ] && echo yes || echo no)"
say "  -- the command the answer names, run while a has no session and db's data is still there:"
nx volume replace db --empty --tenant root/wi
say "  volume replace db --empty: exit $CODE: $(say "$OUT" | tail -2 | tr '\n' ' ' | cut -c1-300)"
ask db
say "  answer after the replace (told new):"
say "$OUT" | sed -n '1,/^unchanged/p' | sed 's/^/    /' | cut -c1-300
say "$OUT" | grep -E 'contents (new|existing)|told that' | sed 's/^/    /' | cut -c1-300
echo "data before node a returns" >"$DBF"
I=$(last)
fakenode a
session a
waitv 60 pg ready ready
say "  pg ready after a returned: gen $(vf pg instance.generation) failures $(vf pg instance.failures); db's file: $(wc -c <"$DBF" 2>/dev/null) bytes ($(cat "$DBF" 2>/dev/null))"
nx decisions --from "$I" --tenant wi
say "$OUT" | sed 's/^/    /' | cut -c1-260 | head -12

say ""
say "== F: who may ask, and the names"
TOKEN_wi=$("$BIN" token add --file "$TOK" --person dora --role admin --tenant wi | tail -1)
TOKEN_wj=$("$BIN" token add --file "$TOK" --person erin --role admin --tenant wj | tail -1)
sleep 1
for who in wi wj none; do
	case $who in wi) tk=$TOKEN_wi ;; wj) tk=$TOKEN_wj ;; none) tk="" ;; esac
	for q in "db --tenant wi" "nosuch --tenant wi" "db --tenant wj"; do
		run env NEXTGEN_TOKEN="$tk" "$BIN" what-if volume ${q%% *} missing ${q#* } --dir "$D"
		say "  token $who, volume $q: exit $CODE: $(say "$OUT" | head -1 | cut -c1-200)"
	done
done
timeit() { local t0 t1 i; t0=$(perl -MTime::HiRes=time -e 'printf "%.0f", time*1000'); for i in 1 2 3 4 5 6 7 8 9 10; do "$@" >/dev/null 2>&1; done; t1=$(perl -MTime::HiRes=time -e 'printf "%.0f", time*1000'); say $(((t1 - t0) / 10)); }
say "  root token, db in wj (exists in wi): $(ask db wj; say "exit $CODE: $OUT")"
say "  root token, zz in wj (exists nowhere): $(ask zz wj; say "exit $CODE: $OUT")"
say "  mean ms of 10, db in wj: $(timeit env NEXTGEN_TOKEN="$TOKEN_owner" "$BIN" what-if volume db missing --tenant wj --dir "$D"); zz in wj: $(timeit env NEXTGEN_TOKEN="$TOKEN_owner" "$BIN" what-if volume zz missing --tenant wj --dir "$D")"
for n in "../db" "wi/db" "db/../db" "%2e%2e" "db?x=1" "$(printf 'd\033[31mb')" "$(head -c 5000 /dev/zero | tr '\0' a)"; do
	ask "$n" wi
	say "  volume name '$(say "$n" | cut -c1-30)' ($(printf %s "$n" | wc -c | tr -d ' ') bytes): exit $CODE: $(say "$OUT" | head -1 | cut -c1-160 | cat -v)"
done
for t in "wj/../wi" "../wi" "root/wi/.." "root" "/root/wi" "root//wi" "$(head -c 70000 /dev/zero | tr '\0' a)"; do
	ask db "$t"
	say "  tenant '$(say "$t" | cut -c1-30)': exit $CODE: $(say "$OUT" | head -1 | cut -c1-200)"
done
run env NEXTGEN_TOKEN="$TOKEN_owner" "$BIN" what-if volume db missing --tenant wi --dir "$D" --json
say "  json of an ask from root: $(printf %s "$OUT" | wc -c | tr -d ' ') bytes; names of wj in it: $(say "$OUT" | grep -c 'root/wj')"

say ""
say "== Q: 200 asks (ASK=$ASK) while applies commit and node a reconnects"
snapfigs() { nx status; say "$OUT" | awk '$1 ~ /^(decisions|admit_turns|decision_refusals|controller_invocations|invocations_report|invocations_due|invocations_change|controller_waits|decision_holds_begun|decision_budget_reads|held_instances|held_diagnoses|damping_writes|undeclared_reads)$/ {printf "%s=%s ", $1, $2}'; }
waitv 60 pg ready ready
say "  figures before: $(snapfigs)"
I=$(last)
if [ "$ASK" = 1 ]; then
	(n=0 ok=0 busy=0; while [ $n -lt 200 ]; do r=$(env NEXTGEN_TOKEN="$TOKEN_owner" "$BIN" what-if volume db missing --tenant wi --dir "$D" 2>&1); case $? in 0) ok=$((ok + 1)) ;; *) busy=$((busy + 1)) ;; esac; n=$((n + 1)); done; say "$ok answered $busy refused" >"$WORK/asks") &
	ALOOP=$!
fi
for i in 1 2 3 4 5 6; do
	printf '{"changes":[{"op":"put","kind":"workload","name":"w1","fields":{"image":"%s","env":{"I":"%s"}}}]}' "$IMG" "$i" >"$WORK/w1-$i.json"
	at "$WORK/w1-$i.json" >/dev/null
	[ $i = 3 ] && { kill -9 "$APID"; wait "$APID" 2>/dev/null; sleep 1; fakenode a; session a; }
	sleep 0.5
done
[ -n "$ALOOP" ] && { wait "$ALOOP"; ALOOP=""; say "  asks: $(cat "$WORK/asks")"; }
waitv 60 w1 instance.generation "$(($(vf w1 instance.generation)))" >/dev/null
waitv 60 w1 ready ready
waitv 60 pg ready ready
sleep 2
say "  figures after: $(snapfigs)"
nx decisions --from "$I"
say "$OUT" | sed -E 's/^[0-9]+\.[0-9]+ //; s/[0-9a-f]{8}-[0-9a-f-]{27}/ID/g; s/[0-9]+ ms/N ms/g' >"$WORK/q-decisions"
say "  decisions in the window: $(grep -c . "$WORK/q-decisions")"
sed 's/^/    /' "$WORK/q-decisions" | cut -c1-200
nx waits
say "  waits: $(say "$OUT" | grep -c .)"
nx status --field undeclared_reads
say "  undeclared_reads $OUT"
say "work: $WORK"
