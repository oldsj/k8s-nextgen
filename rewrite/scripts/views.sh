#!/usr/bin/env bash
# What a person reads, and what a tenant learns by reading, on fake nodes: node/views.py.
#
# Usage: views.sh BIN      BIN holds ngd, ng-fakenode, nextgen and examples/routes. It needs no root.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
python3 "$HERE/node/views.py" "$1"
