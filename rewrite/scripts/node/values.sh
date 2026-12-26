#!/usr/bin/env bash
# What a node gets of its secrets and of the logins to its registries, from a real ngd (PLAN.md, B8).
# `secrets.sh` beside this one has what the node does with them, at its limits and under attack.
#
# Usage, as root: values.sh BIN
#
#   BIN     holds ngd, ng-agent, ng-super, ng-fetch, ng-edge, ng-fakenode and the bundle's mkfs.erofs
#           (bundle/mkfs-erofs.sh), built for this machine
#   RUNSC   the pinned runsc, with its helpers beside it (default /usr/local/bin/runsc)
#
# It needs what secrets.sh needs. The registry is the script's, and so is each password.
#
#   1. a set rotates a running service three times, with no request lost, and the old values are nowhere
#      in the node's memory for secrets;
#   2. a value that ngd cannot open any more: what runs goes on, what would start says what it misses,
#      and it starts once the file is back;
#   3. a private image runs for the tenant that names a registry with its login. A tenant that names the
#      image with no login, or with a wrong one, is refused in the same words while it is on its way and
#      when it is here. No registry is named for an image of another host;
#   4. who has shown the right starts with the registry away. A new password restarts nothing and is
#      not told to the registry before the next start;
#   5. a second node is sent nothing while the work is on the first, and then the values and the login
#      that its own workloads read, and no other, and they are taken back with the workload.
#
# Ends VALUES PASS or VALUES FAIL.
set -euo pipefail
exec python3 -I "$(cd "$(dirname "$0")" && pwd)/agent/values_run.py" "$@"
