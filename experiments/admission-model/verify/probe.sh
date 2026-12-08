#!/usr/bin/env bash
# Usage: ./probe.sh VARIANT PROBE...   runs Probe.tla with cfg/VARIANT.cfg's constants and one invariant per run.
# Prints VARIANT PROBE REACHED|UNREACHED|ERR distinct depth. Short runs: 1 worker, 2 GB, boxed at 5 min.
cd "$(dirname "$0")"; mkdir -p pout pstates
v=$1; shift
for p in "$@"; do
  sed -e 's/^SPECIFICATION Spec$/SPECIFICATION Spec2/' -e "s/^INVARIANTS .*/INVARIANTS $p/" "cfg/$v.cfg" > "pout/$v.$p.cfg"
  rm -rf "pstates/$v.$p"
  timeout 300 java -XX:+UseParallelGC -Xmx2g -cp ../../fencing-model/tools/tla2tools.jar tlc2.TLC -workers 1 -deadlock \
    -config "pout/$v.$p.cfg" -metadir "pstates/$v.$p" Probe.tla > "pout/$v.$p.log" 2>&1
  rc=$?
  ds=$(grep -oE '[0-9]+ distinct states found' "pout/$v.$p.log" | tail -1 | cut -d' ' -f1)
  case $rc in 12) r=REACHED;; 0) r=UNREACHED;; *) r="ERR($rc)";; esac
  echo "$v $p $r ds=$ds"
done
