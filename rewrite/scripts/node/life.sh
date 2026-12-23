#!/usr/bin/env bash
# How an execution is stopped, followed by the next, and remembered, and what a node does with no
# control plane (PLAN.md, B5; ADRs 0028 and 0033). `skeleton.sh` has the kills.
#
# Usage, as root: life.sh BIN
#
#   BIN     holds ng-agent, ng-standin (an example of ng-agent), ng-super and ng-edge, built for this
#           machine
#   RUNSC   the pinned runsc, with its helpers beside it (default /usr/local/bin/runsc)
#
# It needs python3, a static busybox, mkfs.erofs, mkfs.ext4, nft and ip, and a machine that is no node.
# It removes all it made.
#
#   1. stop: by the image's signal, and by the kernel once the grace has passed, also a grace that is
#      changed while it runs or while it is being stopped;
#   2. a new generation: the one before answers until the new one does, and stays if that never does or
#      its image cannot be had; no request is lost, from the node or from another instance, one that is
#      open over the change is answered by the older one, and the newer may call before it is called; the same for one that
#      listens on IPv4 alone and is relayed, also to and from a generation on IPv6;
#   3. output: by position, after the end too, and of the last three ended generations;
#   4. cut off: after 30 s what ended starts again at the same generation, with the control plane's
#      waits, also when the agent was started meanwhile; a job that ended with 0 does not; secrets and
#      declared files are there; every end is told afterwards;
#   5. the agent killed while a tool of its runs: the next one does nothing beside it; a supervisor
#      killed at any time of a start; a gVisor that does not answer;
#   6. an execution of which something cannot be given back, ended or never started: it keeps its user
#      range and has nothing in the network, nothing of its instance starts beside it, and the node's
#      others go on, over an agent that starts too. An agent that waits for a tool of the one before says for which.
#
# Ends LIFE PASS or LIFE FAIL.
set -euo pipefail
exec python3 -I "$(cd "$(dirname "$0")" && pwd)/agent/life.py" "$@"
