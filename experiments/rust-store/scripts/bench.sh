#!/usr/bin/env bash
# bench.sh: one short run per row, the Go member (kvmember) beside rstore, the same client.
#   scripts/bench.sh WORK [SECONDS]
# WORK holds kvmember, rstore and loadgen. Prints commits a second, median and 99th percentile,
# resident memory idle and part-way through the 64-client run, and the member's sync count.
set -u
WORK=$1; S=${2:-5}
row() { # name, c, command...
  local name=$1 c=$2; shift 2
  local D=$WORK/bench; rm -rf "$D"; mkdir -p "$D"
  "$@" --dir "$D" > "$WORK/bench.out" 2>&1 & local P=$!
  for _ in $(seq 500); do [ -f "$D/kvmember.addr" ] && break; sleep 0.02; done
  sleep 1; local idle=$(ps -o rss= -p $P)
  "$WORK/loadgen" --dir "$D" --c 1 --dur 1s --prefix w --out "$WORK/bench.acks" > /dev/null   # warm up
  "$WORK/loadgen" --dir "$D" --c "$c" --dur "${S}s" --prefix m --out "$WORK/bench.acks" > "$WORK/bench.load" & local L=$!
  sleep $(( S / 2 )); local busy=$(ps -o rss= -p $P); wait $L
  printf '%-22s %s | rss idle %d KiB, under load %d KiB\n' "$name" "$(cat "$WORK/bench.load")" "$idle" "$busy"
  kill -TERM $P; wait $P 2>/dev/null
  rm -rf "$D" "$WORK/bench.acks"
}
for c in 1 64; do
  row "go kvmember" $c "$WORK/kvmember" run
  row "rust group" $c "$WORK/rstore" run --sync group
  row "rust each" $c "$WORK/rstore" run --sync each
done
