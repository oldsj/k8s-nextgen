#!/bin/bash
# The controller model, slice 3, attack 7: what a reader with less than cluster-wide reach
# sees. Every token in the demonstration is a cluster-wide admin. This script makes an admin
# of one tenant and asks for the section about its own workload, about another tenant's
# object, and for the commands beside it.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice3-tenant.sh
. "$(dirname "$0")/controllers-slice3-common.sh"
B=$W/t
up "$B" || exit 2
tenant demo >/dev/null; tenant other >/dev/null
cs demo "$(wlenv mine 1)"; cs other "$(wlenv theirs 1)"
MINE=$(idof workload mine demo); THEIRS=$(idof workload theirs other)
T=$(tok root/demo dana)
sleep 1
for what in "explain --id $MINE" "explain workload mine --tenant demo" "explain --id $THEIRS" "explain --id $MINE --json" "waits" "audit" "controllers" "status"; do
	asT "$T" $what
	case $OUT in *"controllers, in the order"*|*"controller:"*|*"node"*"session"*|*theirs*|*"$THEIRS"*) bad "T1 a tenant's admin, \`$what\`: exit $CODE and it prints what the controllers hold: $(say "$OUT" | grep -m1 -E 'controller|theirs' | cut -c1-160)" ;; *) held "T1 a tenant's admin, \`$what\`: exit $CODE: $(say "$OUT" | head -1 | cut -c1-110)" ;; esac
done
asT "$T" get --id "$MINE"; note "get --id of its own workload: exit $CODE"
asT "$T" get --id "$THEIRS"; note "get --id of another tenant's workload: exit $CODE: $(say "$OUT" | head -1 | cut -c1-110)"
stop
summary
