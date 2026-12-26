#!/usr/bin/env bash
# One command takes an install to a newer bundle, and puts back what was there when the new control
# plane does not come up (ADR 0020).
#
# Usage, as root: raise.sh PROGRAMS BUNDLE [alone]
#
#   PROGRAMS   holds nextgen, built with the feature test-key; 2/ngd and 2/ng-agent, built with
#              next-release; ngstore and ng-fakenode; rest-server, the release that the workflow names
#   BUNDLE     the file that bundle/build.sh made. Each bundle that is raised to here is this one with a
#              number of its own, some of its programs changed, and signed with a key that is made here
#   GVISOR     gvisor.tar.bz2 of the release below; it is fetched where this names none
#   IMAGES     a folder that keeps the images that were fetched for the next run
#   alone      only the ten minutes that a control plane waits for a raise that was cut off: twelve minutes
#
# It needs python3, openssl, lvm2, nftables and e2fsprogs, the ports 443, 80 and 7643, and the public
# image of Postgres; and a machine that is no node and has nobody's work on it. amd64 only. A database
# under load and two pages run throughout.
#
#   1. refused, with no file changed and nothing started: a changed byte, a signature of another key and
#      none, a number that is not higher, and a bundle two releases ahead;
#   2. a new control plane that writes its release into the store and then ends, each time: the raise goes
#      back by itself. The store and the secrets are then what the copy was made of, byte for byte, and
#      no instance was started again;
#   3. that raise killed at each of its steps, the way back too. The machine starts its units as a boot
#      does, somebody writes what the control plane takes, and the raise goes on. Whatever was
#      acknowledged is there, each time. Two are led back with `--back`;
#   4. as on a real day: with a snapshot of the store just made, after a control plane that was killed and
#      one that was stopped as it started. The new release has all that was declared, each instance was
#      started once more, on the new gVisor, though the agent was killed in the middle of that; a job
#      runs to its end on the old one, which is then gone; and a unit that a person changed stays;
#   5. a raise that is killed at each of its steps, as in 3, and goes on to its end; once the door was open
#      there is no way back, also where the new control plane opened it by itself, before the unit went
#      over to it (its ten minutes are left out here);
#   6. a raise in the middle of a run of backups, once while restic sends and once with the database's
#      volume frozen and what froze it stopped. Nothing is left frozen or suspended, nor a snapshot, a timer
#      or a program of the run; the database goes on within 10 s; the control plane has the run as cut; and
#      the earlier agent's program stays as long as it could still have a volume to let go;
#   7. a gVisor that starts nothing: the first instance does not come back, and all others stay as they are;
#   8. a control plane that ends at each start: a raise names --mend, and with it mends that and part 7;
#   9. in a raise that is open, `remove` is refused and `remove --purge` leaves nothing.
#
# Ends RAISE PASS or RAISE FAIL. After a failure the machine is left as it is, to be looked at:
# `nextgen remove --purge home` takes it off.
set -euo pipefail

# The release before the one that the bundle has.
RELEASE=20261214.0
SHA512=d35b77097cb495e00b506532a66fd0459563cf20aee32df660eed4c51da48f4f39af2551b30cdca0d4e68c51c421ea78a92da22d6e6d4655d756887df9298181

[ "$#" -ge 2 ] && [ "$(uname -m)" = x86_64 ] || { echo "usage, on amd64: raise.sh PROGRAMS BUNDLE [alone]" >&2; exit 2; }
if [ -z "${GVISOR:-}" ]; then
	GVISOR=$(mktemp)
	trap 'rm -f "$GVISOR"' EXIT
	curl -sSfL --proto '=https' --max-time 600 -o "$GVISOR" "https://storage.googleapis.com/gvisor/releases/release/$RELEASE/x86_64/gvisor.tar.bz2"
fi
echo "$SHA512  $GVISOR" | sha512sum -c --quiet
python3 -I "$(cd "$(dirname "$0")" && pwd)/agent/raise.py" "$1" "$2" "$GVISOR" "${@:3}"
