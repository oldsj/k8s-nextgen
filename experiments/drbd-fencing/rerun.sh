#!/usr/bin/env bash
# rerun.sh : reruns the key results on the laptop. Creates or checks the three Lima VMs (setup.sh), starts C,
# then runs W-b, W-c and N-d, and (optionally, RERUN_DUAL=1) the unsafe dual-primary case D-a.
# Results land in runs/<scenario>-<k>/; each prints one verify line. Pass = lost 0, two_writers false, copies identical.
set -e
D=$(cd "$(dirname "$0")" && pwd)
"$D/setup.sh"
pgrep -f "ctl.py serve" >/dev/null || (nohup python3 "$D/ctl.py" serve >/dev/null 2>&1 &)
python3 "$D/ctl.py" reset 1 1,2
"$D/batch.sh" W-b W-c N-d
if [ -n "$RERUN_DUAL" ]; then "$D/neg.sh" D-a; echo "D-a leaves a split brain; recover with: R secondary, connect --discard-my-data (DRBD guide 7.5)"; fi
