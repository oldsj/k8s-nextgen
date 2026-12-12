#!/usr/bin/env bash
# kill-loop.sh: kill -9 a member under load, again and again, then hold the database to the
# client's record and to a rebuild from the log alone.
#
#   scripts/kill-loop.sh WORK ROUNDS [rstore run flags...]
#
# WORK holds rstore, loadgen and nextgen (built by the README's steps). A fresh store is made in
# WORK/kill. 32 clients send for the whole run; the member is killed with SIGKILL at a random
# moment between 0.1 and 1.9 s after each start, then started again. At the end: rstore check
# (no acknowledged write lost, none applied twice), the live digest against a rebuild from the
# log alone, and the Go build's own `nextgen log verify` on the log Rust wrote.
set -u
WORK=$1; ROUNDS=$2; shift 2
B=$WORK/rstore; D=$WORK/kill
rm -rf "$D" "$WORK"/kill.*
P=; slowest=0
cleanup() { [ -n "$P" ] && kill -9 "$P" 2>/dev/null; [ -n "${LG:-}" ] && kill "$LG" 2>/dev/null; }
trap cleanup EXIT
start() {
  rm -f "$D/kvmember.addr"
  t0=$(python3 -c 'import time;print(time.time_ns())')
  "$B" run --dir "$D" "$@" >> "$WORK/kill.server" 2>&1 & P=$!
  for _ in $(seq 1500); do
    if [ -f "$D/kvmember.addr" ]; then
      ms=$(( ($(python3 -c 'import time;print(time.time_ns())') - t0) / 1000000 )); [ "$ms" -gt "$slowest" ] && slowest=$ms
      return 0
    fi
    kill -0 "$P" 2>/dev/null || break; sleep 0.02
  done
  echo "the member did not start; its output:"; tail -5 "$WORK/kill.server"; exit 1
}
start "$@"
DUR=$(( ROUNDS * 2 + 4 ))
"$WORK/loadgen" --dir "$D" --c 32 --dur "${DUR}s" --prefix k --out "$WORK/kill.acks" > "$WORK/kill.load" 2>&1 & LG=$!
dead=0
for r in $(seq "$ROUNDS"); do
  sleep "0.$(( RANDOM % 10 + 3 ))"; sleep "$(( RANDOM % 2 ))"
  kill -9 "$P" 2>/dev/null || dead=$(( dead + 1 )); wait "$P" 2>/dev/null; P=
  start "$@"
done
wait "$LG"; LG=
kill -TERM "$P"; wait "$P"; P=
echo "rounds $ROUNDS; starts $(grep -c 'leads;' "$WORK/kill.server") of $(( ROUNDS + 1 )); torn tails cut $(grep -c 'cutting a torn' "$WORK/kill.server"); errors $(grep -c 'rstore run:' "$WORK/kill.server"); slowest start to listening ${slowest} ms"
cat "$WORK/kill.load"
ok=0
[ "$dead" = 0 ] || { echo "the member had exited by itself before $dead of the kills"; ok=1; }
"$B" check --db "$D/state.db" "$WORK/kill.acks" || ok=1
live=$("$B" digest --db "$D/state.db")
"$B" rebuild --dir "$D" --out "$WORK/kill.rebuilt.db" > /dev/null
rebuilt=$("$B" digest --db "$WORK/kill.rebuilt.db")
echo "live:    $live"; echo "rebuilt: $rebuilt"
[ "$live" = "$rebuilt" ] || { echo "DIGESTS DIFFER"; ok=1; }
"$WORK/nextgen" log verify --dir "$D" || ok=1
[ $ok = 0 ] && echo "KILL LOOP PASS" || echo "KILL LOOP FAIL"
exit $ok
