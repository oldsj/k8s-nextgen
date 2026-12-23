#!/usr/bin/env bash
# What an instance, and a gVisor process of it that has been taken over, can reach on a real
# machine (PLAN.md, B5): the parts of T3's claim that are about gaining something.
#
# Usage, as root: isolate.sh BIN
#
#   BIN     holds ng-agent, ng-standin (an example of ng-agent), ng-super and ng-edge, built for this
#           machine
#   RUNSC   the pinned runsc, with its helpers beside it (default /usr/local/bin/runsc)
#
# It needs python3, a static busybox, mkfs.erofs, mkfs.ext4, nft, ip, unshare and nsenter, and a
# machine that is no node. It removes all it made.
#
#   1. what the node sees of an instance: users of a range of its own, no group, no capability;
#   2. attempts from inside, as root and as another user;
#   3. attempts by a taken gVisor process, with more than it would hold: every capability of its user
#      namespace, no system-call filter, the node's own files and processes in view;
#   4. the same process with exactly the descriptors gVisor's processes hold: what they are, and that
#      nothing is made or replaced through them where root looks;
#   5. secrets and declared files: whose they are inside, and that no value is on a disk, in a log or in
#      an argument or environment on the node;
#   6. the gateway's program: no privilege, started again when it ends, and gone with its gateway;
#   7. `ng-fetch`, taken over: what it holds and reaches, that it writes in its own folder only, that it
#      cannot pass its image off as another, and that no folders it leaves stop an agent;
#   8. nothing is left.
#
# Ends ISOLATE PASS or ISOLATE FAIL. The one break: the user range taken out of the spec.
set -euo pipefail
exec python3 -I "$(cd "$(dirname "$0")" && pwd)/agent/isolate.py" "$@"
