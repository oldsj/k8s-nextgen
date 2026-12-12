#!/usr/bin/env bash
# groups13-old-node.sh: the independent check's attack 3 on a route narrowed to groups
# (plans/home-cluster.md, "Build log: 1.3"): a real node agent and gateway of the release
# before, against this release's control plane, with a route that has groups; then the agent
# and gateway replaced by this release's, under the running instances.
#
#   . ../local.env; GROUPS_SSH=$MICROVM_SSH NEW=/path/to/this-release-linux OLD=/path/to/release-8-linux \
#       bash verify/attack/groups13-old-node.sh
#
# It runs the real steps' own set-up from scripts/groups.sh on the machine (the server, the
# test provider, two workloads of a stock web server, route web narrowed to group family, route
# other signed-in with no groups), with the agent and the gateway taken from OLD, and then asks
# what a visitor gets instead of the script's steps. The clean-up is scripts/groups.sh's own
# (node-clean), which runs pass or fail. Lines are "ok ..." or "BAD ...". Exit 1 on any BAD.
#
# With G13_STORE8=1 the server is OLD's too at first, on a fixed port, and its store is release
# 8's: the workloads run, then the server alone is replaced by NEW's, which carries the store
# forward under the running node; route web gains its group only then.
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
H=${GROUPS_SSH:?GROUPS_SSH names the machine} NEW=${NEW:?NEW is this release, for Linux} OLD=${OLD:?OLD is release 8, for Linux}
RD=/var/tmp/nextgen-groups
SSHO="-o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=6"
SU="S=''; [ \"\$(id -u)\" = 0 ] || S='sudo -n';"
T=$(mktemp -d "${TMPDIR:-/tmp}/g13old.XXXXXX")
trap 'rm -rf "$T"' EXIT

# The script the machine runs: scripts/groups.sh up to the end of the real steps' set-up, with
# the agent and the gateway started from the old binary, and then the probes below.
awk '/inlog 30 "\$WORK\/gw.log" "1 of those narrowed to groups"/{exit} {print}' "$ROOT/scripts/groups.sh" |
	sed -e 's|NEXTGEN_TEST_HOOKS=1 "\$BIN" agent |NEXTGEN_TEST_HOOKS=1 "${AGENT_BIN:-$BIN}" agent |' \
		-e 's|--clear-groups "\$BIN" gateway |--clear-groups "${AGENT_BIN:-$BIN}" gateway |' \
		-e 's|--listen-tls 127.0.0.1:0 |--listen-tls 127.0.0.1:${G13_TLS_PORT:-0} |' \
		-e 's|^\tstart_server "\$BIN"$|\tstart_server "${SERVER_BIN:-$BIN}"|' \
		-e 's|^CLI=\$BIN |CLI=${SERVER_BIN:-$BIN} |' \
		-e 's|^\tpy apps "\$ZONE" "\$IMAGE" "\$WORK/default.conf" >"\$WORK/apps.json"$|\tpy apps "$ZONE" "$IMAGE" "$WORK/default.conf" \| nogroups >"$WORK/apps.json"|' \
		-e 's|^py() {|nogroups() { if [ -n "${SERVER_BIN:-}" ]; then python3 -I -c '"'"'import json,sys; d=json.load(sys.stdin); [c["fields"].pop("groups",None) for c in d["changes"]]; print(json.dumps(d))'"'"'; else cat; fi; }\npy() {|' >"$T/old-node.sh"
for want in 'listen-tls 127.0.0.1:${G13_TLS_PORT:-0} ' 'start_server "${SERVER_BIN:-$BIN}"' 'CLI=${SERVER_BIN:-$BIN} ' '| nogroups >"$WORK/apps.json"' 'nogroups() {'; do
	grep -qF -- "$want" "$T/old-node.sh" || { echo "scripts/groups.sh no longer has a line this attack changes: $want" >&2; exit 2; }
done
grep -q 'AGENT_BIN:-$BIN}" agent' "$T/old-node.sh" && grep -q 'AGENT_BIN:-$BIN}" gateway' "$T/old-node.sh" || { echo "scripts/groups.sh no longer has the lines this attack changes" >&2; exit 2; }
cat >>"$T/old-node.sh" <<'PROBE'
	OKN=0 BADN=0
	ok() { OKN=$((OKN + 1)); say "ok  $*"; }
	bad() { BADN=$((BADN + 1)); say "BAD $*"; }
	appreqs() { applog "$1" | grep -c "^app: "; }
	# window TAG COOKIE WHERE: after a change that shuts the cookie's person out has been applied,
	# ask every 0.1 s until the answer is not 200; say how long the person was still served.
	window() {
		local t0 served=0 t1
		t0=$(date +%s.%N)
		while :; do
			req -H "Cookie: __Host-nextgen-sign-in=$2" "https://web.$ZONE/?as=$1"
			[ "$CODE" = 200 ] || break
			served=$((served + 1))
			[ $served -gt 400 ] && break
			sleep 0.1
		done
		t1=$(date +%s.%N)
		say "after the change was applied, on $3: still served $served times over $(python3 -I -c "print('%.1f' % ($t1 - $t0))") s, then $CODE"
		sleep 1
		say "the app's lines for those requests: $(applog web | grep -c "as=$1 ")"
		[ "$served" = 0 ] && ok "the change bit at the next request on $3" || bad "the change did not bite at the next request on $3: $served requests were served after the apply returned"
	}
	if [ -n "${SERVER_BIN:-}" ]; then
		say ""
		say "== a release 8 store under a release 8 node; the server alone replaced by this release's"
		nx 0 status --field cluster_version
		say "the store's cluster version, made and served by the old server: $OUT"
		nx any get route web --tenant groups --field groups
		[ "$CODE" != 0 ] && ok "route web, as release 8 holds it, has no groups field ($(say "$OUT" | tail -1 | cut -c1-120))" || bad "the release 8 route has a groups field: $OUT"
		S8=$(pgrep -f 'runsc-sandbox' | sort | tr '\n' ' ')
		nx any view workload web --tenant groups
		V8=$(say "$OUT" | grep -iE 'generation|instance|started|restart' | head -8)
		person bob-2 bob "&groups=guests"
		newjar bob8
		upto "$J" "https://web.$ZONE/?as=bob8" && finish "$J" "$DONE"
		until_code 30 200 -b "$J" -c "$J" "https://web.$ZONE/?as=bob8" && ok "under release 8, bob (signed in) is served at web, which has no groups yet" || bad "bob is not served at web under release 8: $CODE"
		BWEB8=$(cookie "$J" "web.$ZONE" __Host-nextgen-sign-in)
		stop_server
		CLI=$BIN
		start_server "$BIN"
		inlog 20 "$D.out" "brings this store forward from cluster version 8, in one finalize entry"
		sed -n '/brings this store/,/finalize written/p' "$D.out" | sed 's/^/    /'
		[ "$(grep -c 'finalize written' "$D.out")" = 1 ] && ok "one finalize entry was written" || bad "finalize lines: $(grep -c 'finalize written' "$D.out")"
		sessions 1
		[ "$(fig cluster_version)" = 9 ] && [ "$(fig failed_entries)" = 0 ] && ok "cluster version 9, no failed entry, and the old agent's session is open again" || bad "cluster version $(fig cluster_version), failed entries $(fig failed_entries)"
		sleep 5
		S9=$(pgrep -f 'runsc-sandbox' | sort | tr '\n' ' ')
		nx any view workload web --tenant groups
		V9=$(say "$OUT" | grep -iE 'generation|instance|started|restart' | head -8)
		[ -n "$S8" ] && [ "$S8" = "$S9" ] && ok "the sandboxes are the same processes across the raise ($S8)" || bad "the sandbox processes changed across the raise: $S8 then $S9"
		[ "$V8" = "$V9" ] && ok "the workload's view names the same generation and instance across the raise" || { say "before: $V8"; say "after: $V9"; bad "the workload's view changed across the raise"; }
		req -H "Cookie: __Host-nextgen-sign-in=$BWEB8" "https://web.$ZONE/?as=bob8-after"
		[ "$CODE" = 200 ] && ok "bob's sign-in from before the raise still serves him at web, which still has no groups" || bad "bob's cookie from before the raise got $CODE at web"
		py route web "$ZONE" signed-in '["family"]' >"$WORK/web-groups.json"
		nx 0 apply -f "$WORK/web-groups.json" --tenant groups
		say "route web is given the group family (the apply has returned)"
		window "bob8-groups" "$BWEB8" "the old node, which is no longer sent the route"
	fi
	say ""
	say "== the release before's agent and gateway, this release's control plane"
	say "the agent is $("$AGENT_BIN" debug protocol --newest 2>&1 | tail -1) at most; the server is $("$BIN" debug protocol --newest 2>&1 | tail -1)"
	sleep 5
	say "the old gateway: $(grep 'loaded:' "$WORK/gw.log" | tail -1 | cut -c1-200)"
	say "the server logged: $(grep -h 'is not sent to node' "$D.err" "$D.out" | tail -1 | cut -c1-400)"
	nx any node "$NODE"
	say "the node's view: $(say "$OUT" | grep 'not served' | cut -c1-400)"
	say "$OUT" | grep -q 'not served.*groups/web' && ok "the node's view says route web is not served there" || bad "the node's view has no not served line for route web"
	say "$OUT" | grep -qE 'family|guests|admins' && bad "the node's view names a group" || ok "the node's view names no group"
	grep -hE 'family|guests|admins' "$D.err" "$D.out" "$A.out" "$WORK/gw.log" | head -3
	grep -qhE 'family|guests|admins' "$D.err" "$D.out" "$A.out" "$WORK/gw.log" && bad "a log names a group" || ok "the server's, the agent's and the gateway's logs name no group"
	n0=$(appreqs web)
	req -H 'Accept: text/html' "https://web.$ZONE/?as=visitor"
	say "a visitor with no sign-in, at web: $CODE: $(head -c 160 "$B" | tr '\n' ' ')"
	[ "$CODE" = 200 ] && bad "a visitor is served at web by the old node" || ok "a visitor with no sign-in is not served at web (got $CODE)"
	person bob-2 bob "&groups=guests"
	newjar bob
	upto "$J" "https://other.$ZONE/?as=bob" && finish "$J" "$DONE"
	until_code 30 200 -b "$J" -c "$J" "https://other.$ZONE/?as=bob" && ok "bob, signed in, is served at other by the old node (no groups there)" || bad "bob is not served at other by the old node: $CODE"
	BC=$(cookie "$J" "other.$ZONE" __Host-nextgen-sign-in)
	req -b "$J" -c "$J" -H 'Accept: text/html' "https://web.$ZONE/?as=bob"
	say "bob, signed in at other, loading web: $CODE: $(head -c 160 "$B" | tr '\n' ' ')"
	[ "$CODE" = 200 ] && bad "bob, in none of web's groups, is served at web by the old node" || ok "bob is not served at web by the old node (got $CODE)"
	req -H "Cookie: __Host-nextgen-sign-in=$BC" "https://web.$ZONE/?as=bob-cookie"
	[ "$CODE" = 200 ] && bad "bob's cookie from other is served at web by the old node" || ok "nor with his cookie from other sent by hand (got $CODE)"
	person alice-1 alice "&groups=family"
	newjar alice
	start "$J" "https://web.$ZONE/?as=alice"
	say "alice, in web's group, loading web on the old node: $CODE (she cannot use the route until the agent is upgraded)"
	sleep 1
	[ "$(appreqs web)" = "$n0" ] && ok "the app behind web saw no request ($n0 lines before and after)" || bad "the app behind web saw a request: $(applog web | tail -2)"

	say ""
	say "== the agent and the gateway replaced by this release's, the instances left running"
	nx any view workload web --tenant groups
	V0=$(say "$OUT" | grep -iE 'generation|instance|started|restart' | head -8)
	S0=$(pgrep -f 'runsc-sandbox' | sort | tr '\n' ' ')
	kill -TERM "$GPID" "$NPID" 2>/dev/null
	wait "$GPID" "$NPID" 2>/dev/null
	rm -f /run/nextgen/gateway.sock
	AGENT_BIN=$BIN
	node_up
	inlog 60 "$WORK/gw.log" "1 of those narrowed to groups"
	say "the new gateway: $(grep 'loaded:' "$WORK/gw.log" | tail -1 | cut -c1-200)"
	sleep 3
	S1=$(pgrep -f 'runsc-sandbox' | sort | tr '\n' ' ')
	nx any view workload web --tenant groups
	V1=$(say "$OUT" | grep -iE 'generation|instance|started|restart' | head -8)
	[ -n "$S0" ] && [ "$S0" = "$S1" ] && ok "the sandboxes are the same processes before and after the agent was replaced ($S0)" || bad "the sandbox processes changed: $S0 then $S1"
	[ "$V0" = "$V1" ] && ok "the workload's view names the same generation and instance" || { say "the view before: $V0"; say "the view after: $V1"; bad "the workload's view changed"; }
	newjar alice2
	upto "$J" "https://web.$ZONE/?as=alice" && finish "$J" "$DONE"
	until_code 30 200 -b "$J" -c "$J" "https://web.$ZONE/?as=alice" && ok "after the upgrade alice, in the group, is served at web" || bad "alice is not served at web after the upgrade: $CODE"
	person bob-2 bob "&groups=guests"
	newjar bob2
	upto "$J" "https://web.$ZONE/?as=bob"
	finish "$J" "$DONE"
	[ "$CODE" = 403 ] && ok "and bob gets 403 at the hand-over" || bad "bob got $CODE at web's hand-over after the upgrade"
	req -H "Cookie: __Host-nextgen-sign-in=$BC" "https://web.$ZONE/?as=bob-cookie"
	[ "$CODE" != 200 ] && ok "bob's cookie from other, minted by the old gateway, is not served at web by the new one (got $CODE)" || bad "bob's old cookie from other is served at web"
	sleep 1
	# a change of the route's groups on the new node: how soon it bites for a person it shuts out
	AWEB=$(cookie "$WORK/jar.alice2" "web.$ZONE" __Host-nextgen-sign-in)
	py route web "$ZONE" signed-in '["admins"]' >"$WORK/web-admins.json"
	nx 0 apply -f "$WORK/web-admins.json" --tenant groups
	py route web "$ZONE" signed-in '["family"]' >"$WORK/web-family.json"
	for i in 1 2 3; do
		window "alice-shut-out-$i" "$AWEB" "the new node"
		nx 0 apply -f "$WORK/web-family.json" --tenant groups
		until_code 30 200 -H "Cookie: __Host-nextgen-sign-in=$AWEB" "https://web.$ZONE/?as=alice-back-$i" || say "alice was not served again after the group came back: $CODE"
		[ $i = 3 ] || nx 0 apply -f "$WORK/web-admins.json" --tenant groups
	done
	sleep 1
	if [ -n "${BWEB8:-}" ]; then
		req -H "Cookie: __Host-nextgen-sign-in=$BWEB8" "https://web.$ZONE/?as=bob8-new-gateway"
		[ "$CODE" = 403 ] && ok "bob's cookie for web from before the raise and before the group gets 403 from the new gateway" || bad "bob's cookie from before the raise got $CODE at web from the new gateway"
		applog web | grep -E 'bob8-new-gateway|as=bob ' | grep -q . && bad "the app behind web saw bob after the node was upgraded: $(applog web | grep bob | tail -2)" || ok "the app behind web saw nothing of bob's once the new gateway held the route"
	else
		applog web | grep -q 'subject=bob' && bad "the app behind web saw bob: $(applog web | grep bob | head -2)" || ok "the app behind web has no line of bob's ($(appreqs web) lines, alice's)"
	fi
	say ""
	say "$OKN ok, $BADN BAD"
	[ "$BADN" = 0 ] && PASSED=1
	[ "$BADN" = 0 ]
	exit $?
fi
PROBE
bash -n "$T/old-node.sh" || { echo "the made script does not parse" >&2; exit 2; }

ssh $SSHO "$H" "$SU [ -e $RD ] && { echo '$RD exists on the machine: another run is in progress, or a failed one left it' >&2; exit 1; }; \$S mkdir -p $RD/bin && \$S chmod 755 $RD $RD/bin && \$S chown -R \$(id -u) $RD" &&
	ssh $SSHO "$H" "cat > $RD/bin/nextgen && chmod 755 $RD/bin/nextgen" <"$NEW" &&
	ssh $SSHO "$H" "cat > $RD/bin/nextgen-old && chmod 755 $RD/bin/nextgen-old" <"$OLD" &&
	ssh $SSHO "$H" "cat > $RD/old-node.sh" <"$T/old-node.sh" &&
	ssh $SSHO "$H" "cat > $RD/groups.sh" <"$ROOT/scripts/groups.sh" || { echo "copying to the machine failed" >&2; exit 2; }
rc=1
ssh $SSHO "$H" "$SU \$S env GROUPS_INSIDE=1 NEXTGEN=$RD/bin/nextgen AGENT_BIN=$RD/bin/nextgen-old $([ "${G13_STORE8:-0}" = 1 ] && echo "SERVER_BIN=$RD/bin/nextgen-old G13_TLS_PORT=28500") TMPDIR=$RD GROUPS_IMAGE_MIRROR=${GROUPS_IMAGE_MIRROR:-0} bash $RD/old-node.sh node" && rc=0
echo ""
echo "== clean-up on the machine"
ssh $SSHO "$H" "$SU \$S pkill -TERM -f '^$RD/bin/nextgen-old ' ; sleep 1; \$S pkill -KILL -f '^$RD/bin/nextgen-old '; \$S env GROUPS_INSIDE=1 NEXTGEN=$RD/bin/nextgen TMPDIR=$RD bash $RD/groups.sh node-clean"
ssh $SSHO "$H" "$SU \$S $RD/bin/nextgen-old agent clean 2>&1 | tail -1; pgrep -af '^$RD/bin/' | head -5"
if [ $rc = 0 ] || [ "${G13_REMOVE:-1}" = 1 ]; then
	ssh $SSHO "$H" "$SU \$S rm -rf $RD" && echo "removed $RD on the machine"
fi
exit $rc
