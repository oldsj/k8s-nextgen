#!/usr/bin/env bash
# Level 1 attack: deleting an outer domain strands a route whose inner domain has no certificate.
#
# Seen at commit f1e9695: the check behind R0407 and R0408 asks whether some declared domain
# names the route's host after the change. It does not ask whether that domain has a
# certificate. So an outer domain can be deleted while the inner domain that would take its
# route has not been issued a certificate, or never will be. The delete is accepted, the
# route still reads live, and the host fails its handshake from then on. One changeset that
# declares the inner domain and deletes the outer one does the same until the inner
# certificate is issued.
#
# Run as root on the machine, with the level 1 installation up (scripts/home1.sh, stopped
# after its step 4): the workload "page", and no domain yet at the test bed's parent zone.
#
#   level1-outer-delete.sh TB_ENV DOMAIN_JSON
#     TB_ENV: the output of `testbed.sh up`, saved to a file
#     DOMAIN_JSON: the filled examples/home1/domain.json that declared "trial"
set -u
. "$1"
BIN=${NEXTGEN:-/usr/local/bin/nextgen}
ADDR=${HOME1_ADDR:-$(ip -4 -o addr show scope global | awk '{ split($4, a, "/"); print a[1]; exit }')}
PZ=$TESTBED_PARENT_ZONE
H=inner.$PZ
nx() { NEXTGEN_TOKEN=$(cat /etc/nextgen/owner.token) "$BIN" "$@" --server http://127.0.0.1:7600; }
get() { curl -sS -m 3 -o /dev/null -w '%{http_code}' --cacert "$TESTBED_ISSUING_ROOT" --resolve "$H:443:$ADDR" "https://$H/" 2>/dev/null; }
# dom NAME DOMAIN: the trial's domain changeset under another name and domain, with no zone
dom() {
	python3 -I - "$1" "$2" "$DOMAIN_JSON" <<'PY'
import json, sys
d = json.load(open(sys.argv[3]))
c = d["changes"][0]
c["name"] = sys.argv[1]
c["fields"]["domain"] = sys.argv[2]
c["fields"].pop("zone", None)
print(json.dumps(d))
PY
}
DOMAIN_JSON=$2
tmp=$(mktemp -d)

dom outer "$PZ" >"$tmp/outer.json"
nx apply -f "$tmp/outer.json" --tenant root | tail -1
printf '{"changes": [{"op": "put", "kind": "route", "name": "inner", "fields": {"host": "%s", "to": "page", "port": 8080, "who": "public"}}]}' "$H" >"$tmp/route.json"
nx apply -f "$tmp/route.json" --tenant home | tail -1
for _ in $(seq 1 60); do
	[ "$(get)" = 200 ] && break
	sleep 0.5
done
before=$(get)
echo "served by the outer domain's certificate: $H -> $before"
# The inner domain is below the zone's apex and names no zone, so its self-check never passes.
dom inner "$H" >"$tmp/inner.json"
nx apply -f "$tmp/inner.json" --tenant root | tail -1
sleep 5
echo "with the inner domain declared and failing: $H -> $(get)"
out=$(nx delete domain outer --tenant root 2>&1)
echo "delete domain outer: $(printf '%s\n' "$out" | head -2 | tr '\n' ' ')"
sleep 6
after=$(get)
echo "after: $H -> $after"
rm -rf "$tmp"
[ "$before" = 200 ] && [ "$after" = 200 ] && echo "HELD: the route is still served" ||
	echo "DEFECT: the route went from $before to $after; the delete was not refused"
