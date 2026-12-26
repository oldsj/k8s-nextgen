#!/usr/bin/env bash
# The sandbox's and the network's rows of PLAN.md section 5 on this machine: m6, m7, s4 and the node's
# part of s2. It judges nothing: scripts/budget.sh does, by its lines `row ID VALUE`.
#
# Usage, as root: figures.sh BIN      as limits.sh, on a machine that does nothing else
set -euo pipefail
exec python3 -I "$(cd "$(dirname "$0")" && pwd)/agent/figures.py" "$@"
