#!/usr/bin/env bash
# Level 1 attack: a certificate that reaches renew_at is never renewed.
#
# Seen at commit 3adffd1: the controller orders again, the authority issues, and the decision
# that would record the new certificate is refused (P0203, "domain is set when the certificate
# is made"), because the update row carries the certificate's domain field. R0402 opens, the
# controller tries again after 1 min, 2 min, 4 min and so on, each try takes one more
# certificate from the authority, and the gateway serves the old one past its expiry.
#
# Run as root on the machine, with the level 1 installation up (scripts/home1.sh, stopped
# after its step 4), the domain "trial" declared, the route "page" served, and the test bed's
# Pebble restarted with "validityPeriod": 150 in its config before the domain was declared.
#
#   level1-renewal.sh TB_ENV      TB_ENV: the output of `testbed.sh up`, saved to a file
set -u
. "$1"
BIN=${NEXTGEN:-/usr/local/bin/nextgen}
ADDR=${HOME1_ADDR:-$(ip -4 -o addr show scope global | awk '{ split($4, a, "/"); print a[1]; exit }')}
PAGE=page.$TESTBED_ZONE
nx() { NEXTGEN_TOKEN=$(cat /etc/nextgen/owner.token) "$BIN" "$@" --server http://127.0.0.1:7600; }
get() { curl -sS -m 3 -o /dev/null -w '%{http_code}' --cacert "$TESTBED_ISSUING_ROOT" --resolve "$PAGE:443:$ADDR" "https://$PAGE/" 2>/dev/null; }

na=$(nx get certificate trial --tenant root --field not_after)
echo "not_after $na, renew_at $(nx get certificate trial --tenant root --field renew_at)"
end=$(date -d "$na" +%s)
out=$(mktemp)
while [ "$(date +%s)" -lt $((end + 12)) ]; do
	printf '%s %s\n' "$(date +%s)" "$(get)" >>"$out"
	sleep 0.25
done
awk -v e="$end" '{ k = ($1 < e) ? "before not_after" : "after not_after"; n[k " -> " $2]++ }
	END { for (x in n) print "  " x ": " n[x] " requests" }' "$out" | sort
rm -f "$out"
echo "certificate decisions: $(nx decisions --from 1.0 --kind certificate --count)   (2 if it was renewed)"
journalctl -u nextgen-server --since '-200s' --no-pager -o cat | grep 'certificates:' | cut -c1-200
[ "$(get)" = 200 ] && echo "HELD: the page answers with a verified certificate after the first one expired" ||
	echo "DEFECT: the page does not verify after the first certificate expired"
