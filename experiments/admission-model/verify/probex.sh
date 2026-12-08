#!/usr/bin/env bash
# Usage: ./probe.sh VARIANT PROBE...   runs ProbeX.tla with cfg/VARIANT.cfg's constants and one invariant per run.
# Prints VARIANT PROBE REACHED|UNREACHED|ERR distinct depth. Short runs: 1 worker, 2 GB, boxed at 5 min.
cd "$(dirname "$0")"; mkdir -p pxout pxstates
v=$1; shift
for p in "$@"; do
  if [ -n "$LONG" ]; then while [ "$(pgrep -fl tlc2.TLC | grep -vc " timeout ")" -ge 2 ]; do sleep 15; done; sleep 1; fi
  sed -e 's/^SPECIFICATION Spec$/SPECIFICATION Spec2/' -e "s/^INVARIANTS .*/INVARIANTS $p/" "cfg/$v.cfg" > "pxout/$v.$p.cfg"
  rm -rf "pxstates/$v.$p"
  timeout ${BOX:-300} java -XX:+UseParallelGC -Xmx${HEAP:-2g} -cp ../../fencing-model/tools/tla2tools.jar tlc2.TLC -workers ${W:-1} -deadlock \
    -config "pxout/$v.$p.cfg" -metadir "pxstates/$v.$p" ProbeX.tla > "pxout/$v.$p.log" 2>&1
  rc=$?
  ds=$(grep -oE '[0-9]+ distinct states found' "pxout/$v.$p.log" | tail -1 | cut -d' ' -f1)
  case $rc in 12) r=REACHED;; 0) r=UNREACHED;; *) r="ERR($rc)";; esac
  echo "$v $p $r ds=$ds"
done
