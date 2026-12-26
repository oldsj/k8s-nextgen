#!/usr/bin/env bash
# The control plane's half of backups, on a fake node that carries out the runs: node/copies.py.
#
# Usage: backups-control.sh BIN      BIN holds ngd, ng-fakenode and nextgen. It needs no root.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
python3 "$HERE/node/copies.py" "$1"
