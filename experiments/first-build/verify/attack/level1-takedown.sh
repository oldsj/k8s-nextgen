#!/usr/bin/env bash
# Level 1 attack: declaring a domain takes a served route off the gateway.
#
# Seen at commit 3adffd1: a route's host is matched to the narrowest declared domain. A domain
# declared later at exactly a served route's host becomes that narrowest domain, its wildcard
# does not cover its own apex, and the route is dropped from the node's assignment. The plan
# and the apply of the domain say nothing about the route, no diagnosis opens on the route,
# and the host answers 404 from then on. Neither a domain nor a route can be deleted in this
# stage (P0504), so the way back is to change one of them.
#
# Run as root on the machine, with the level 1 installation up (scripts/home1.sh, stopped
# after its step 4): the domain "trial" with its certificate, and the workload "page".
#
#   level1-takedown.sh TB_ENV DOMAIN_JSON
#     TB_ENV: the output of `testbed.sh up`, saved to a file
#     DOMAIN_JSON: the filled examples/home1/domain.json that declared "trial"
set -u
. "$1"
BIN=${NEXTGEN:-/usr/local/bin/nextgen}
ADDR=${HOME1_ADDR:-$(ip -4 -o addr show scope global | awk '{ split($4, a, "/"); print a[1]; exit }')}
H=victim.$TESTBED_ZONE
nx() { NEXTGEN_TOKEN=$(cat /etc/nextgen/owner.token) "$BIN" "$@" --server http://127.0.0.1:7600; }
get() { curl -sS -m 3 -o /dev/null -w '%{http_code}' --cacert "$TESTBED_ISSUING_ROOT" --resolve "$H:443:$ADDR" "https://$H/" 2>/dev/null; }
tmp=$(mktemp -d)

printf '{"changes": [{"op": "put", "kind": "route", "name": "victim", "fields": {"host": "%s", "to": "page", "port": 8080, "who": "public"}}]}' "$H" >"$tmp/route.json"
nx apply -f "$tmp/route.json" --tenant home | tail -1
for _ in $(seq 1 40); do
	[ "$(get)" = 200 ] && break
	sleep 0.5
done
before=$(get)
echo "before the domain is declared: $H -> $before"
python3 -I - "$H" "$2" >"$tmp/domain.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[2]))
c = d["changes"][0]
c["name"] = "victim"
c["fields"]["domain"] = sys.argv[1]
print(json.dumps(d))
PY
echo "the domain's plan, lines that name the route: $(nx plan -f "$tmp/domain.json" --tenant root 2>&1 | grep -c 'route victim')"
nx apply -f "$tmp/domain.json" --tenant root | tail -1
sleep 6
after=$(get)
echo "after: $H -> $after"
rm -rf "$tmp"
[ "$before" = 200 ] && [ "$after" = 200 ] && echo "HELD: the route is still served" ||
	echo "DEFECT: the route went from $before to $after with no refusal and no diagnosis"
