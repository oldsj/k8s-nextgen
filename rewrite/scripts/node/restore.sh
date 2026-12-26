#!/usr/bin/env bash
# An application comes back from its backups as it was at one instant (PLAN.md, C3; ADR 0006): a real ngd, a
# real node with restic, `rest-server` for a target, and the command `nextgen volume restore`.
#
# Usage, as root: restore.sh BIN
#
#   BIN, RUNSC, CACHE   as for backups-run.sh, whose needs of the machine are this one's too
#
# A database, and a second workload that puts the number n into it and then into its own file, each synced.
# The first line that it prints is how many numbers it finds in both. A third workload has a volume of its own.
#
#   1. a workload starts again on a volume that was backed up, which the kernel would not mount as the run
#      left its device, and on one that a run still has a snapshot of: that run is cut.
#      Back to the instant of a run: the numbers since are gone from both, and the file's last one is the
#      database's or one below. Owners, modes, times, attributes and links are as they were. What was replaced
#      is set aside with all that it holds, and stays when the volume group is nearly full, while a copy of
#      another tenant goes. A workload that was held before is still held;
#   2. cut off, one after the other: the command once it has written, ngd, restic for longer than a minute, the
#      agent while restic writes, and the agent just before the last step of a volume. Nothing starts before
#      all is there, and the same command ends it;
#   3. two restores planned from one state, of two runs. The one that comes while the other goes on is refused
#      with R0309, the one that comes after it with P0529, and what is there is of one run, whole;
#   4. the target has lost what one of three volumes was. The others are made, and the group is nearly full:
#      every copy of what was replaced is there, and of the same tenant one that was deleted. A lift is refused, nothing starts, and a backup of another
#      tenant's volume ends well between two tries. The lost one is given up for an empty one, and another
#      restore brings all of it;
#   5. a copy that the control plane has decided to remove, and a restore that comes before the node heard of
#      it: the node keeps the copy until the restore is over, and removes it then;
#   6. a volume group without room for a second set: refused, and nothing has changed.
#
# Ends RESTORE PASS or RESTORE FAIL. It takes about six minutes.
set -euo pipefail
exec python3 -I "$(cd "$(dirname "$0")" && pwd)/agent/restore.py" "$@"
