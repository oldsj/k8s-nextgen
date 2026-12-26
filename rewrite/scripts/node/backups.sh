#!/usr/bin/env bash
# Runs of backups on a real node, from the freeze to the check at the target (PLAN.md, C1; ADR 0006), under
# a control plane that the script plays.
#
# Usage, as root: backups.sh BIN
#
#   BIN     holds ng-agent, ng-standin (an example of ng-agent), ng-super, ng-fetch, ng-edge and
#           mkfs.erofs, built for this machine, and restic and rest-server, the releases that PLAN.md pins
#   RUNSC   the pinned runsc, with its helpers beside it (default /usr/local/bin/runsc)
#   CACHE   a folder to keep the fetched image in (default: none, and it is fetched)
#
# It needs python3, openssl, lvm2, mkfs.erofs, mkfs.ext4, nft and ip, systemd as process 1, and a machine
# that is no node. It runs on a virtual machine alone. It freezes, and makes snapshots of, file systems that
# it made itself on a loop device, whose file is its own. It removes all it made.
#
# A database and a second workload that calls it: that one puts the number n into the database, then into
# its own file, each synced, and so on. Its target is `rest-server`, append-only, behind a proxy with TLS that
# can lose what is sent, or hold it.
#
#   1. a run of both volumes. Each is restored from the target: the file's last number is the database's, or
#      one below, and every number that was acknowledged before the instant that the run states is in both.
#      Over all the runs: the most memory that restic took;
#   2. a target that says yes to a pack and loses it: no good backup. One whose packs are cut short: that
#      volume has none, and the others of the run have;
#   3. the 10 s. In the freeze: the agent is stopped; what freezes is; that is, and the agent is killed; both
#      are stopped; an `lvcreate` hangs; and after it, an `lvremove` is killed with the volume suspended. No
#      write waits as long as 10 s or fails, and nothing stays frozen, suspended or named `ngsnap-`;
#   4. the agent killed while restic sends: the run is told as cut, its snapshots go, and the one after it is
#      good. A run that is withdrawn while its target does not answer ends too. And the first again, with
#      all that the kernel had of the volumes gone meanwhile, as after a power cut;
#   5. a volume that somebody else thaws while the snapshots are made: they are of two instants, and the run
#      has failed;
#   6. a target that comes back empty: told as a loss, and nothing is written there. Once it is back as it
#      was, the next run is good;
#   7. what restic can reach on the node: the one snapshot, and no login is in anyone's sight;
#   9. a drain, with which a purge and a shutdown begin, while restic sends and in the freeze, with what
#      freezes stopped: it waits until that is undone, and leaves nothing.
#
# Part 8, a person who asks for a backup, comes with the control plane's half. Ends BACKUPS PASS or BACKUPS
# FAIL.
set -euo pipefail
exec python3 -I "$(cd "$(dirname "$0")" && pwd)/agent/backups.py" "$@"
