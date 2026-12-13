#!/usr/bin/env bash
# one-application.sh: one application, operated (plans/one-application.md). One step group for
# each slice of the plan; each PASS line carries its slice's letter and the plan's words. A step
# that needs a machine names its variable and prints SKIP with the step's name when it is not
# set; the steps on this computer always run. It exits 1 when a group fails, else 0.
#
#   scripts/one-application.sh            # every group
#   scripts/one-application.sh X W0 I     # only the groups named
#   NEXTGEN=/path/to/nextgen scripts/one-application.sh   # a prebuilt binary; no vet, no build
#
# The groups live in scripts/one-application.d/, one file for each kind of frame, and each file's
# header says what its groups need and rely on:
#
#   fake.sh   groups that run on one server and one fake node on this computer:
#             X    one command says what is wrong: `nextgen problems` (decision 8)
#             B    backups pointed with one command: `backup target set`, `backup list` (decision 5);
#                  B.1 to B.4 on a node and a target machine (OA_NODE_SSH, OA_TARGET_SSH)
#             R    yesterday's data by one command: `volume restore` (decision 7); R.2 and R.3
#                  on a real node with the application and its two volumes backed up (R_SSH)
#   walk.sh   W0   the walk as it stands today: W0.self on this computer; W0.0 to W0.6 on the
#             machines N and D (ONEAPP_N_SSH, ONEAPP_D_SSH) and the walk's folder (ONEAPP_WORK)
#   install.sh  I  a node that holds data, install --data: I.0 on this computer; I.1 to I.5 on one
#             machine with a second empty disk (ONEAPP_I_SSH, ONEAPP_SSH_CONFIG, ONEAPP_I_DISK)
#   upgrade.sh  U  an upgrade that says what it is, and pulls first: U.1, U.2, U.5 on a fake node;
#             U.3, U.4 on one machine (ONEAPP_B_SSH, ONEAPP_SSH_CONFIG)
#   credential.sh  C  a credential rotated by one command (decision 6): C.1s, C.1f, C.2, C.3f, C.4
#             on a fake node; C.1, C.3, C.5 on a node with the application (ONEAPP_C_SSH, ONEAPP_SSH_CONFIG)
#   device.sh  D  another device: D.1p and D.1 on this computer (a server, a fake node, the gateway
#             in its test mode, curl); D.1 again and D.2 to D.5 in the browser on the machines N
#             and D (ONEAPP_N_SSH, ONEAPP_D_SSH), N after W0.0
#   M        the cost, measured: `scripts/measure-app.sh check`, which prints M.1 to M.5, on the
#             measurement named by MEASURE_SETTINGS (a settings file); skipped when it is not set
#
# A slice adds its steps to the file whose frame it uses, or brings a file of its own and a line
# in the table below.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
# GROUPS-OF-A-FILE:FILE, in the order they run.
TABLE="X,B,R:fake.sh W0:walk.sh I:install.sh U:upgrade.sh C:credential.sh D:device.sh M:-"
ALL=""
for row in $TABLE; do ALL="$ALL ${row%%:*}"; done
ALL=$(echo "$ALL" | tr ',' ' ')
ALL=${ALL# }
WANT=${*:-$ALL}
for g in $WANT; do
	case " $ALL " in *" $g "*) ;; *)
		echo "usage: scripts/one-application.sh [$ALL]...: no group $g" >&2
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
	if [ "$file" = - ]; then
		# M: the measurement's own check.
		if [ -n "${MEASURE_SETTINGS:-}" ]; then
			bash "$HERE/measure-app.sh" -c "$MEASURE_SETTINGS" check || bad=1
		else
			echo "SKIP M.1 to M.5: MEASURE_SETTINGS is not set (scripts/measure-app.sh check prints them)"
		fi
		continue
	fi
	# shellcheck disable=SC2086 # the groups, one word each
	bash "$HERE/one-application.d/$file" $mine || bad=1
done
echo ""
if [ $bad = 0 ]; then echo "PASS one application: groups $WANT"; else echo "FAIL one application: a group failed, above"; fi
exit $bad
