#!/bin/bash
# Usage: ./probe.sh VARIANT PROBE [timeout-seconds]
# Runs VARIANT's settings (from ../MC_VARIANT.cfg) with only PROBE as invariant, -workers 1.
cd "$(dirname "$0")"
v=$1; p=$2; to=${3:-300}
cp ../Upgrade.tla .
mkdir -p cfg out
sed -e '/^INVARIANTS/d' -e '/^PROPERTY/d' -e 's/^SPECIFICATION .*/SPECIFICATION Spec/' "../MC_$v.cfg" > "cfg/$v-$p.cfg"
echo "INVARIANTS $p" >> "cfg/$v-$p.cfg"
log="out/$v-$p.log"
timeout $to java -XX:+UseParallelGC -Xmx3g -cp ../../../fencing-model/tools/tla2tools.jar tlc2.TLC -workers 1 -deadlock -noGenerateSpecTE \
  -config "cfg/$v-$p.cfg" -metadir "states/$v-$p" UpgradeV.tla > "$log" 2>&1
rc=$?
rm -rf "states/$v-$p"
res=$(grep -oE "Invariant [A-Za-z0-9]+ is violated|No error has been found|Error: .*" "$log" | head -1)
ds=$(grep -oE "[0-9]+ distinct states found" "$log" | tail -1 | cut -d' ' -f1)
dp=$(grep -oE "depth of the complete state graph search is [0-9]+" "$log" | grep -oE "[0-9]+$")
case $rc in 0) verdict="HOLDS(unreached)";; 12) verdict="violated(reached)";; 124) verdict="TIMEOUT";; *) verdict="rc=$rc";; esac
printf "%-20s %-26s %-18s states=%-9s depth=%s\n" "$v" "$p" "$verdict" "$ds" "$dp"
