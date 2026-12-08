#!/usr/bin/env bash
# usage: batch.sh NAME MEMBERS "run1 loc args..." "run2 loc args..." ...   (runs in the OrbStack machine, fetches, decomposes the leader trace)
cd "$(dirname "$0")/.."
name=$1; members=$2; shift 2
runs=()
for spec in "$@"; do
  set -- $spec; run=$1; loc=$2; shift 2
  orb -m "${ORB_VM:?set ORB_VM to the OrbStack machine}" -u root bash -c "SEED=${SEED:-5k} GOMAXPROCS=${GOMAXPROCS:-7} $PWD/scripts/runv.sh $run $members $loc $* --steps ${STEPS:-2000:120} --deadline 5m" >> results/$name.log 2>&1
  scripts/fetch.sh $run
  runs+=($run)
done
for run in "${runs[@]}"; do
  for m in $(seq 1 $members); do
    f=results/$run-m$m-trace.csv
    [ "$(wc -l < $f)" -gt 1000 ] && python3 scripts/decompose.py $f
  done
done > results/$name.txt 2>&1
