#!/usr/bin/env bash
# One command makes a cluster on a clean machine, a second machine joins by one file, and what is
# removed leaves nothing (PLAN.md, B11; ADRs 0014 and 0032).
#
# Usage, as root: install.sh BIN BUNDLE [short|timed|reboot|rebooted]
#
#   BIN        holds ng-fakenode, built for this machine
#   BUNDLE     the file that bundle/build.sh made. All is done by the `nextgen` in it
#   short      leaves out parts 7 and 8
#   timed      part 7 alone, for scripts/budget.sh
#   reboot     installs, puts a database under load and restarts this machine by itself. Then
#   rebooted   once it is up again, says how the database fared, and removes all
#
# It needs python3, lvm2, nftables and e2fsprogs, the ports 443, 80 and 7643, and the public image
# of Postgres; and a machine that is no node and has nobody's work on it: what it removes is the node.
# The volumes are on files. It compares the machine with how it was before: all of /etc, the names of
# what is in our folders and beside them, and all that a node makes in the kernel. Not compared: the
# journal, the backups that useradd and userdel leave (/etc/passwd-) and the locks of one that was
# killed, the empty folders in which LVM keeps its own, and /run/netns and kernel modules, which stay
# until a restart. Nor is `dmeventd`: the system itself starts it where it makes a group active that
# has a snapshot.
#
#   1. what is missing is told in one answer, and nothing is changed: a system, a kernel, a package,
#      room, a port, a disk that holds something; then whoever is not root, an address, a name and an
#      account that no install made, which a purge leaves too. A bundle with a changed byte is refused by
#      the file's name, and nothing of it is started;
#   2. an install killed at each of its steps, one after the other, goes on from there. Once more
#      changes nothing. None of them uses the credential that the person has in use, which is of another
#      cluster. What it says comes next works as it is said, as root and with a copy of one's own;
#   3. nothing is written over: another cluster's name, a store with no root key, one with no settings
#      and a credential of another cluster are refused by name; a unit that a person changed is told and
#      stays;
#   4. the control plane has no root, no capability and nowhere else to write, by systemd's own reading
#      and by the kernel's; ngd refuses root. The first changeset is applied;
#   5. Postgres under load: a drain is refused while an agent runs, no stop of the agent ends anything,
#      and the drain ends the database by its signal, whole, before its volume goes, in the time that was
#      declared once it ran, which the next agent tells as no failure of the database: it runs again at
#      once, and no problem is open;
#   6. a purge with another name is refused and stops nothing, and so is one with a mount of somebody in a
#      folder that it deletes; `remove` leaves the data, and an install goes on from it, but not where the
#      store's folder is empty; `remove --purge` leaves nothing;
#   7. the time of an install with nothing in its way (PLAN.md, row i1), with volumes on a disk. A volume
#      of somebody else in the group stops a purge, also one that is made while the purge runs, and stays.
#      A purge that is cut off once the group is gone leaves the next one the disk to clear, and it does,
#      but not another disk that has the name by then;
#   8. this machine joins a control plane by one file, once, as `nextgen node add` says, after a file that
#      came too late; it joins again after it was removed while it was away; and is taken off again.
#
# Ends INSTALL PASS or INSTALL FAIL. After a failure the machine is left as it is, to be looked at:
# `nextgen remove --purge NAME` takes it off.
set -euo pipefail
exec python3 -I "$(cd "$(dirname "$0")" && pwd)/agent/install.py" "$@"
