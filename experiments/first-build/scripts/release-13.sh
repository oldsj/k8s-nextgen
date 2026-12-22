#!/usr/bin/env bash
# release-13.sh: release 13 (plans/release-13.md). One step group for each slice of the plan;
# each PASS line carries its slice's letter and the plan's words. A step that needs a machine
# names its variable and prints SKIP with the step's name when it is not set; the steps on this
# computer always run. It exits 1 when a group fails, else 0.
#
#   scripts/release-13.sh            # every group
#   scripts/release-13.sh T          # only the groups named
#   NEXTGEN=/path/to/nextgen scripts/release-13.sh   # a prebuilt binary; no vet, no build
#
# The groups live in scripts/release-13.d/, one file each, and each file's header says what
# its group needs and relies on:
#
#   set.sh    T    a backup set, the control plane's half (slice T1): T.1 to T.10 on fake nodes
#   node.sh   Tn   a backup set, the node's half (slice T2): Tn.1 to Tn.5 on one machine (T2_SSH);
#                  with no machine each step prints SKIP naming the variable
#   listed.sh  L  a backup set listed and restored as one (slice L): L.1 to L.5 on a fake node and a fake target
#   now.sh     N  a backup now, of a set and of the store (slice N): N.1 to N.8 on a fake node
#   removed.sh  D  a removed call is diagnosed, R0119 (slice D): D.1 to D.5 on a fake node
#   machines.sh X  a set on machines, the demonstration (X): 1.1 to X.h on X_NODE_SSH and X_TARGET_SSH, else SKIP
#
# The shapes of slice S0 are scripts/release-13-shapes.sh, run on its own. A slice adds its
# file under scripts/release-13.d/ and its row in the table below.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
# GROUPS-OF-A-FILE:FILE, in the order they run.
TABLE="T:set.sh Tn:node.sh L:listed.sh N:now.sh D:removed.sh X:machines.sh"
ALL=""
for row in $TABLE; do ALL="$ALL ${row%%:*}"; done
ALL=$(echo "$ALL" | tr ',' ' ')
ALL=${ALL# }
WANT=${*:-$ALL}
for g in $WANT; do
	case " $ALL " in *" $g "*) ;; *)
		echo "usage: scripts/release-13.sh [$ALL]...: no group $g" >&2
		exit 2
		;;
	esac
done
bad=0
for row in $TABLE; do
	groups=$(echo "${row%%:*}" | tr ',' ' ') file=${row#*:} mine=""
	for g in $groups; do
		case " $WANT " in *" $g "*) mine="$mine $g" ;; esac
	done
	[ -n "$mine" ] || continue
	# node.sh takes step numbers, not group names: it is given none and runs every step.
	case $file in node.sh) mine="" ;; esac
	# shellcheck disable=SC2086 # the groups, one word each
	bash "$HERE/release-13.d/$file" $mine || bad=1
done
echo ""
if [ $bad = 0 ]; then echo "PASS release 13: groups $WANT"; else echo "FAIL release 13: a group failed, above"; fi
exit $bad
