#!/usr/bin/env bash
# An instance takes no more of a real machine than it was given (PLAN.md, B5): the part of T3's claim
# that is about harm. A neighbor answers all the while.
#
# Usage, as root: limits.sh BIN
#
#   BIN     holds ng-agent, ng-standin (an example of ng-agent), ng-super and ng-edge, built for this
#           machine
#   RUNSC   the pinned runsc, with its helpers beside it (default /usr/local/bin/runsc)
#
# It needs python3, a static busybox, mkfs.erofs, mkfs.ext4, nft and ip, a machine that is no node, and
# 1 GiB of free disk, on which it makes the node's own. It removes all it made.
#
#   1. the limits are in the cgroup's own files before the application runs, which sees its own;
#   2. memory: an application that takes more ends, whole, and its end says why and shows the peak;
#   3. processes: one that starts them without end gets no more than its number;
#   4. the disk: a write past the limit fails and the application goes on; a taken gVisor process that
#      writes past gVisor's own limit is stopped by the size of the execution's filesystem;
#   5. /tmp and a scratch folder have a size, and one that is full ends nothing;
#   6. output without end: at most 1 MiB is kept, written at a bounded rate, and a gap is told;
#   7. every CPU wanted, by an application with as many busy processes as it may have;
#   8. the node's own disk: a twentieth of it stays free, of what an instance is given and of what a
#      taken ng-fetch takes, in bytes and in files; and unused images go for what then fits, only.
#
# Ends LIMITS PASS or LIMITS FAIL. Two breaks: the limits not written to the cgroup, and the
# execution's folder left on the node's own filesystem.
set -euo pipefail
exec python3 -I "$(cd "$(dirname "$0")" && pwd)/agent/limits.py" "$@"
