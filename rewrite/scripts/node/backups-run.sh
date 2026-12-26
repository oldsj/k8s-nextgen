#!/usr/bin/env bash
# The backups of an application, from the control plane that orders them to the target and back (PLAN.md, C1;
# ADR 0006): a real ngd, a real node with restic, and `rest-server`, append-only, behind TLS.
#
# Usage, as root: backups-run.sh BIN
#
#   BIN     holds what backups.sh needs, and beside it ngd, ng-fakenode, nextgen and `repository`, an example
#           of ng-crypto that says from the root key where a volume's backups are and what opens them
#   RUNSC, CACHE   as for backups.sh, whose needs of the machine are this one's too
#
# A database and a second workload that calls it, each on its volume: that one puts the number n into the
# database, then into its own file, each synced. Each volume says that it is backed up every minute.
#
#   1. a target is declared, and nobody asks: a run comes, whose one record has both volumes and is good.
#      Both are restored, with keys from the root key. The file's last number is the database's or one below,
#      and every number that was acknowledged before the instant of the record is in both. The next run, a
#      minute after it, is good too, in the same repositories;
#   2. the agent is killed while restic sends: the record says `cut`, no snapshot is left, and the run after
#      the pause is good;
#   3. `nextgen backup now`, with ngd killed and started again before its run has ended: one run, whose record
#      names who asked, and the command ends with it. A reader of another tenant is told what they would be
#      of a tenant that is not there.
#
# Ends BACKUPS-RUN PASS or BACKUPS-RUN FAIL. It takes about four minutes, most of them two periods and a
# pause.
set -euo pipefail
exec python3 -I "$(cd "$(dirname "$0")" && pwd)/agent/backups_run.py" "$@"
