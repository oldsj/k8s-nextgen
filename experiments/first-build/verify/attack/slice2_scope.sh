#!/bin/sh
# Stage 3 slice 2 verifier, attack 1: a token granted only demo/sub, against every route the
# server's mux registers. Source slice2_setup.sh's output first (env file as $1).
# Prints, per request, the HTTP status, the time in ms and the first 160 bytes of the body.
. "$1"
BASE=http://$(cat "$D/nextgen.addr")
TOKEN=${TOKEN:-$P2}
req() { # METHOD PATH [BODY]
	if [ -n "${3:-}" ]; then
		r=$(curl -s -m 3 -o "$WORK/body" -w '%{http_code} %{time_total}' -X "$1" -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' --data "$3" "$BASE$2")
	else
		r=$(curl -s -m 3 -o "$WORK/body" -w '%{http_code} %{time_total}' -X "$1" -H "Authorization: Bearer $TOKEN" "$BASE$2")
	fi
	printf '%-70s %s  %s\n' "$1 $2" "$r" "$(head -c 160 "$WORK/body" | tr '\n' ' ')"
}
NOPE=01a25b74-0000-7000-8000-000000000000
for t in root/demo/sub demo/sub root/demo demo root root/demo/sib demo/sib root/demo/nope demo/sub/nope; do
	req GET "/v1/object?tenant=$t&kind=ticket&name=s"
	req GET "/v1/object?tenant=$t&kind=ticket&name=a"
	req GET "/v1/object?tenant=$t&kind=ticket&name=sibt"
	req GET "/v1/object?tenant=$t&kind=ticket&name=nope"
	req GET "/v1/object?tenant=$t&kind=nokind&name=nope"
	req GET "/v1/object?tenant=$t&kind=tenant&name=sub"
	req GET "/v1/object?tenant=$t&kind=ticket&name=a&at=$I0"
	req GET "/v1/objects?tenant=$t&kind=ticket"
	req GET "/v1/objects?tenant=$t&kind=ticket&at=$I0"
	req GET "/v1/objects?tenant=$t&kind=grant"
	req GET "/v1/objects?tenant=$t&kind=actor"
	req GET "/v1/objects?tenant=$t&kind=kind"
	req GET "/v1/objects?tenant=$t&kind=tenant"
	req GET "/v1/diff?tenant=$t&from=$I0&to=$I3"
	req GET "/v1/changesets?tenant=$t"
	req GET "/v1/decisions?from=1.1&tenant=$t"
	req GET "/v1/secret/list?tenant=$t"
	req GET "/v1/check/outcomes?tenant=$t"
	req GET "/v1/view?tenant=$t&workload=w"
	req GET "/v1/explain?tenant=$t&kind=ticket&name=a"
	req POST "/v1/plan?tenant=$t" '{"tenant":"'$t'","changeset":{"changes":[{"op":"put","kind":"ticket","name":"z","fields":{"size":"1","team":"q"}}]}}'
	req POST "/v1/apply?tenant=$t" '{"tenant":"'$t'","changeset":{"changes":[{"op":"put","kind":"ticket","name":"z","fields":{"size":"1","team":"q"}}]}}'
done
for id in $TS $TA $TSIB $X $Y $NOPE; do
	req GET "/v1/object?id=$id"
	req GET "/v1/object?id=$id&at=$I0"
	req GET "/v1/object?id=$id&at=$I3"
	req GET "/v1/object?id=$id&tenant=demo/sub"
	req GET "/v1/history?id=$id"
	req GET "/v1/history?id=$id&tenant=demo/sub"
	req GET "/v1/diff?id=$id&from=$I0&to=$I3"
	req GET "/v1/diff?id=$id&from=$I0&to=$I3&tenant=demo/sub"
	req GET "/v1/explain?id=$id"
done
req GET "/v1/status"
req GET "/v1/subscribe?tenant=demo/sub"
req GET "/v1/node?name=x"
req GET "/v1/secret/show?tenant=demo/sub&name=x"
req POST "/v1/secret/plan" '{}'
req POST "/v1/secret/apply" '{}'
req POST "/v1/secret/reveal" '{}'
req POST "/v1/snapshot" '{}'
req POST "/v1/restore/live" '{}'
req POST "/v1/approve" '{}'
req POST "/v1/node/remove" '{}'
req POST "/v1/volume/replace" '{}'
req POST "/v1/test/crash" '{"point":"none"}'
req GET "/v1/debug"
