#!/usr/bin/env bash
# What a node's identity opens for whoever has a copy of it, and what is left of it once the node is
# removed (PLAN.md, B11b; ADR 0014). `control.py` beside this one has what a removed node leaves to the
# next one of its name.
#
# Usage, as root: stolen-node.sh BIN
#
#   BIN     holds ngd, ng-agent, ng-super, ng-fetch, ng-edge, ng-fakenode and the bundle's mkfs.erofs
#           (bundle/mkfs-erofs.sh), built for this machine
#   RUNSC   the pinned runsc, with its helpers beside it (default /usr/local/bin/runsc)
#
# It needs python3, a static busybox, lvm2, mkfs.erofs, mkfs.ext4, nft, ip and unshare, and a machine
# that is no node. It runs on a virtual machine alone: its volume group is on a file of its own, and
# LVM is told of no other disk. It removes all it made.
#
#   1. the node's identity copied to another machine: the agent there refuses it, and connects to no one;
#   2. its key taken out of the file, and its used join file: neither opens a session beside the node's;
#   3. a copy of the machine's whole disk on another machine, with its machine ID: the agent there is told
#      that the node has its session, starts nothing for longer than a node that is cut off waits, and the
#      first goes on. The control plane's log tells of it. The copy has no volumes: one kernel cannot have
#      a volume group twice;
#   4. another node says that it runs the node's instance, and that this has ended: nothing comes of it;
#   5. the node is removed: its agent stops all that runs, deletes the key and ends. The volume and its
#      data stay on the machine. What has no volume goes to another node, with its identity and its
#      address, and what has one waits;
#   6. the key and the join file of the removed node open nothing, also once another has its name, and an
#      agent that is given the old identity again ends as the first did. The machine joins again by a new
#      file: it is given nothing of what it had, and the volume stays as it is.
#
# Ends STOLEN-NODE PASS or STOLEN-NODE FAIL.
set -euo pipefail
exec python3 -I "$(cd "$(dirname "$0")" && pwd)/agent/stolen_run.py" "$@"
