#!/usr/bin/env bash
# What the controllers decide and what they say of it, on fake nodes: node/controllers.py. With
# FIGURES=1 also the CPU that placing 500 instances takes (row n1 of PLAN.md), node/placing.py,
# printed and not judged, on a machine that does nothing else.
#
# Usage: [FIGURES=1] controllers.sh BIN      BIN holds ngd and ng-fakenode. It needs no root.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
python3 "$HERE/node/controllers.py" "$1"
[ -z "${FIGURES:-}" ] || python3 "$HERE/node/placing.py" "$1"
