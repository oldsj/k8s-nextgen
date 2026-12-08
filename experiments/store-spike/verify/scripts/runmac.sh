#!/usr/bin/env bash
# Native macOS run (the laptop's SSD): raft log sync chosen by RAFT_SYNC (full|barrier|fsync); SQLite uses plain fsync
# (SQLite's default on macOS: fullfsync off), which reaches only the drive's cache.
# usage: runmac.sh RUN MEMBERS member-args...
set -uo pipefail
cd "$(dirname "$0")/.."
W=${W:-${TMPDIR:-/tmp}/sv}
BIN=$PWD/bin/storespike-darwin
run=$1; members=$2; shift 2
mkdir -p $W/seed $W/results
[ -f $W/seed/5k.db ] || $BIN seed --seedsize 5k --out $W/seed/5k.db 2>&1 | tail -1
peers=$(for i in $(seq 1 $members); do printf "127.0.0.1:%d," $((7000+i)); done); peers=${peers%,}
pids=()
for i in $(seq 1 $members); do
  d=$W/run/$run-m$i; mkdir -p $d; cp -c $W/seed/5k.db $d/store.db
  STORE_RESULTS=$W/results GOMAXPROCS=${GOMAXPROCS:-2} $BIN member --run $run --size 5k --db $d/store.db --raft $d/raft --id $i --peers $peers \
    --trace $W/results/$run-m$i-trace.csv "$@" > $W/results/$run-m$i.log 2>&1 &
  pids+=($!)
done
wait "${pids[@]}"
rm -rf $W/run/$run-m*
mv $W/results/$run-* results/
