#!/usr/bin/env bash
# The budgets of PLAN.md section 5, measured on this machine: one table by one command, of the
# programs in the bundle and nothing else.
#
# Usage, as root: budget.sh BIN BUNDLE [PART...]
#
#   BIN      holds what is not in a bundle, built for this machine: ng-fakenode and the example
#            ng-standin; `ngd-plain`, which is ngd with the feature plain-listener and the bundle's
#            profile; and `harness` and `judge`, which are scripts/harness and scripts/edge as
#            `CGO_ENABLED=0 go build` makes them
#   BUNDLE   the file that bundle/build.sh made. All else comes from it, runsc too
#   PART     only these, for a row that is taken again. All of them add up to about 80 minutes:
#
#     sizes    b1, b3    of the programs in the bundle
#     node     m1, m2, m4, c1, c2, s2, a node of a real ngd: each state of it for 3 minutes, then the
#                        median, or the share, of 10. s2 is seen from outside, by asking again and again
#     load     m3        an ngd with no node: after 5,000 applies of one workload each by 8 clients
#                        (m3.load), then after 20 lists of 1,000 workloads (m3.lists), what those lists
#                        alone added (m3.growth), and the same in a store that has 300 secrets, after
#                        the look at their values that comes each 10 minutes (m3.secrets)
#     sandbox  m6, m7, s4          node/figures.sh
#     store    s1, a1, a2          measure.sh --programs, beside this disk's own synced writes
#     place    n1                  node/placing.py
#     edge     m5                  edge.sh
#     names    s3                  node/names.sh, its part `own`
#     install  i1                  node/install.sh, its part `timed`
#
#   COMMIT   what the lines call the build (default: this tree's commit)
#
# b2, the time of a build, is not here: check-all.sh and gate.sh print it. The machine is no node, does
# nothing else, and has what those scripts need. The documented size is 2 CPUs and 2 GiB. It removes all
# it made.
#
# Each row is one line: id, value, budget, unit, machine, commit, with a tab between two. A line that
# begins with # says more and is not judged. It ends BUDGET PASS, or BUDGET FAIL when a row is missed or
# a script failed. A row that is missed or within a tenth of its budget is named at the end, to be
# taken twice more.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
[ "$#" -ge 2 ] && [ -d "$1" ] && [ -f "$2" ] || { echo "usage: budget.sh BIN BUNDLE [PART...]" >&2; exit 2; }
[ "$(id -u)" -eq 0 ] || { echo "budget.sh: it needs root" >&2; exit 2; }
export COMMIT=${COMMIT:-$(git -C "$HERE" rev-parse --short HEAD 2>/dev/null || echo unknown)}
WORK=$(mktemp -d /var/tmp/ngbudget.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
chmod 755 "$WORK"
tar -C "$WORK" --no-same-owner -xzf "$2"
mkdir "$WORK/plain"
cp "$1"/{ng-fakenode,ng-standin} "$WORK/nextgen/"
# measure.sh runs as a user that owns nothing, and may not read the tree.
cp "$1"/{harness,judge} "$HERE/measure.sh" "$WORK/plain/"
cp "$1/ngd-plain" "$WORK/plain/ngd"
python3 -I "$HERE/node/budget.py" "$WORK/nextgen" "$(realpath -- "$2")" "${@:3}"
