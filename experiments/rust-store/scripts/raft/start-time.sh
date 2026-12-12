#!/usr/bin/env bash
# start-time.sh: one member (no network), filled to about 300,000 entries with sync none so the
# fill is quick, then stopped and started again; once with snapshots off, once with a snapshot
# every SNAP entries keeping KEEP entries behind it. Each start prints how long it took to read
# the log and to serve. The state machine is SQLite on disk, so a start does not load a snapshot:
# it opens the database and reads the log kept after the last compaction. A last start follows
# a kill -9 under load.
source "$(dirname "$0")/lib.sh"
D=${D:-$HOME/rust-raft-spike/data/start-time}; N=${N:-300000}; SNAP=${SNAP:-50000}; KEEP=${KEEP:-1000}
rm -rf "$D"; mkdir -p "$D"
exec > >(tee "$D/out.txt") 2>&1
one() { # one NAME FLAGS...: start a single member in D/NAME, wait for its address
  local n=$1; shift
  rm -f "$D/$n/kvmember.addr"; mkdir -p "$D/$n"
  local t0=$(date +%s%N)
  "$BIN" run --dir "$D/$n" "$@" >>"$D/$n.log" 2>&1 &
  disown
  until [ -s "$D/$n/kvmember.addr" ]; do sleep 0.01; done
  echo "  $n: serving after $(( ($(date +%s%N) - t0) / 1000000 )) ms by the clock; member says: $(grep "up in" "$D/$n.log" | tail -1 | sed 's/; listening.*//')"
}
st() { curl -s "http://$(cat "$D/$1/kvmember.addr")/status"; }
for v in nosnap snap; do
  if [ $v = snap ]; then F="--snapshot-every $SNAP --keep $KEEP"; else F=""; fi
  echo "== $v: flags --sync none $F"
  one $v --sync none $F
  r=0
  while :; do
    last=$(st $v | python3 -c 'import json,sys; print(json.load(sys.stdin)["LastLog"])')
    [ "$last" -ge "$N" ] && break
    "$LG" --dir "$D/$v" --c 64 --dur 5s --prefix "$v$r" --out "$D/$v-acks-$r.txt" | sed 's/^/  fill: /'
    r=$((r+1))
  done
  echo "  filled: $(st $v)"
  stop_one() { local p; p=$(cat "$D/$1/pid"); kill "$p"; while kill -0 "$p" 2>/dev/null; do sleep 0.05; done; }
  stop_one $v
  echo "  on disk: log $(du -sm "$D/$v/raft" | cut -f1) MB in $(ls "$D/$v/raft" | grep -c seg) segments, state.db $(du -sm "$D/$v/state.db" | cut -f1) MB, snap $(du -sm "$D/$v/snap" | cut -f1) MB"
  for k in 1 2; do one $v --sync none $F; stop_one $v; done
  echo "  then 3 s of load, kill -9, and a start:"
  one $v --sync none $F
  "$LG" --dir "$D/$v" --c 64 --dur 3s --prefix "$v-k" --out "$D/$v-acks-k.txt" >/dev/null &
  LGP=$!; sleep 2.5; kill -9 "$(cat "$D/$v/pid")"; wait "$LGP"
  one $v --sync none $F; stop_one $v
done
