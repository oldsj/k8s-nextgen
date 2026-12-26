#!/usr/bin/env bash
# A volume on a real node, from its making to its removal (PLAN.md, B9; ADR 0006): one writer at a
# time, no data lost whoever is killed when, and nothing written that holds anything.
#
# Usage, as root: volumes.sh BIN [cut|after]
#
#   BIN     holds ng-agent, ng-standin (an example of ng-agent), ng-super, ng-fetch, ng-edge and
#           mkfs.erofs, built for this machine
#   cut     cuts this machine's power by itself, under load. Nothing else may run on it. Then
#   after   once it is up again, goes on from there, cuts it once more, and says how it ended
#   RUNSC   the pinned runsc, with its helpers beside it (default /usr/local/bin/runsc)
#   CACHE   a folder to keep the fetched image in (default: none, and it is fetched)
#
# It needs python3, a static busybox, lvm2, mkfs.erofs, mkfs.ext4, nft and ip, and a machine that is no
# node. It runs on a virtual machine alone, and writes to loop devices alone, whose files are its own:
# it looks before each such command, and LVM is told of no other disk. It removes all it made.
#
#   1. `volume-group`: a disk with a byte in its middle, one whose partition table was wiped and one
#      that is mounted are refused, and hold what they held; an empty one is taken, and again;
#   2. a volume is made once, with its label, is given to nobody while the store does not know yet that it
#      was made, and is there for the next generation; a workload that is deleted leaves it as it is. gVisor's
#      kernel can open nothing of it and holds only what the application has open, and what an
#      application synced, in each of three ways, is on the disk at once;
#   3. Postgres under load through ten kills, of its instance, of the agent and of its sandbox's kernel:
#      each row that it acknowledged is there, and its own check of its files finds nothing;
#   4. the agent killed before each tool of a making, a mount, a new generation, a setting aside, a taking
#      back and a removal, and while each tool runs that writes: one volume, with its data;
#   5. an execution that cannot be given back, and one that writes still when it is over: the next
#      generation waits, and so does another workload, and a third with a volume of its own starts;
#   6. a generation whose image cannot be had: the older one goes on;
#   7. another store's volume of the name, a volume with no label, a group that is full, a volume whose
#      file system has failed, is another one or is not there: each is said, and nothing is done to it;
#   8. a group that comes late: nothing is missing meanwhile, nor gone;
#   9. a group on a file, which the agent attaches itself.
#
# Ends VOLUMES PASS or VOLUMES FAIL.
set -euo pipefail
exec python3 -I "$(cd "$(dirname "$0")" && pwd)/agent/volumes.py" "$@"
