#!/usr/bin/env bash
# scripts/calibrate.sh   gates G1 to G5 on sf-0, under the lock; results to results/calibration/
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
source "$HERE/../../local.env"
kc() { kubectl --context "$SPIKE_KCTX" -n "$SPIKE_NS" "$@"; }
REV=$(git -C "$ROOT/../.." rev-parse --short "${FIRSTBUILD_REV:-9aa4194}")
COPYFILE_DISABLE=1 tar --no-xattrs -C "$ROOT/scripts/in-pod" -czf - . | kc exec -i sf-0 -- tar -xzf - -C /work/scripts
"$HERE/lock.sh" acquire
trap '"$HERE/lock.sh" release' EXIT
kc exec sf-0 -- bash -c "rm -f /work/results/.cal.done; REV=$REV ONLY_G4=${ONLY_G4:-0} setsid nohup bash -c 'bash /work/scripts/calibrate.sh > /work/results/calibration.log 2>&1; touch /work/results/.cal.done' >/dev/null 2>&1 < /dev/null &"
sleep 30
until kc exec sf-0 -- test -f /work/results/.cal.done; do sleep 30; done
kc exec sf-0 -- tar -C /work/results -czf - calibration calibration.log | tar -xzf - -C "$ROOT/results"
cat "$ROOT/results/calibration/g3.txt"
