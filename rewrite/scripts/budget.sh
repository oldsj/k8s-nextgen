#!/usr/bin/env bash
# The budgets of PLAN.md section 5, measured on this machine: m1 to m4, c1 and c2. The other rows
# come with B14.
#
# Usage: budget.sh BIN [m3]
#
#   BIN     holds ngd, ng-agent, ng-super, ng-fetch, ng-edge and ng-fakenode, release builds as they
#           ship, for this machine
#   m3      only the rows of an ngd with no node, which need no root: about 15 minutes, of the 70 or
#           so of all of them
#   RUNSC   the pinned runsc, with its helpers beside it (default /usr/local/bin/runsc)
#   COMMIT  what the lines call the build (default: this tree's commit)
#
# All the rows need root, what life.sh needs, and a machine that is no node and does nothing else.
# The documented size is 2 CPUs and 2 GiB. It removes all it made.
#
# Each row is one line: id, value, budget, unit, machine, commit, with a tab between two. A line that
# begins with # says more and is not judged.
#
#   m1        ngd at rest with one node: VmRSS, the median of 10 minutes after 3
#   m2        ngd with a page, what it calls and a secret that it reads, the same way
#   m3.load   ngd with no node, after 5,000 applies of one workload each by 8 clients
#   m3.lists  then after 20 lists of 1,000 workloads
#   m3.growth what those lists alone added: the 8 MiB between the two budgets above
#   m3.secrets  as m3.lists, in a store that has 300 secrets too, and after the look at their values
#             that comes each 10 minutes
#   m4.1, m4.26  ng-agent with 1 instance and with 26, as m1
#   c1.0, c1.26  ngd's share of one CPU over those 10 minutes, with one node and nothing on it, and with
#             26 instances
#   c2        ng-agent's, with 26 instances
#
# Ends BUDGET PASS, or BUDGET FAIL when a row is over its budget. The break: ngd built with
# `--features break-lists`, which collects a list whole before it sends it, fails m3.growth.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
export COMMIT=${COMMIT:-$(git -C "$HERE" rev-parse --short HEAD 2>/dev/null || echo unknown)}
exec python3 -I "$HERE/node/budget.py" "$@"
