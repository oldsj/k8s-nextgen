#!/usr/bin/env bash
# What the controllers decide and what they say of it, on fake nodes: node/controllers.py.
#
# Usage: controllers.sh BIN      BIN holds ngd and ng-fakenode. It needs no root.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
exec python3 "$HERE/node/controllers.py" "$1"
