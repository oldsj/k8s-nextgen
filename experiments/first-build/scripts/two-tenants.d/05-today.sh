# Slice S1 of plans/two-tenants.md: what holds between two tenants at release 8, each row of
# the table that is built, shown across tenants a and b from both sides. Sourced by
# scripts/two-tenants.sh after its setup (see its header); not run on its own.
#
# rows: reads.objects=S1.1 reads.output=S1.2 reads.usage=S1.3 reads.diagnoses=S1.4
# rows: reads.cluster=S1.5 writes.writer=S1.6 writes.volumes=S1.7 names.route=S1.8
# rows: names.root=S1.9 names.object=S1.10 net.call=S1.11 cp.writes=S1.12 cp.reads=LISTED
# fake: s1-log-a=print:1s,s1-log-b=print:1s,s1-crash=exit:1
#
# Every object it makes is named s1-*. In each tenant X (a and b), written with WRITER_X:
# volumes s1-data, s1-spare and s1-vol-X, a workload s1-web that mounts s1-data, s1-log-X that prints a
# line a second, s1-crash that exits 1, a kind s1kindX, and a route s1-web at s1-X.d.example.com.
# In the root, by the owner: a secret dns, a gateway edge on the fake node and a domain d for
# d.example.com. A read across the line is checked against the answer for an object that does
# not exist, so "not yours" and "absent" must be the same bytes.

other() { if [ "$1" = a ]; then say b; else say a; fi; }
person() { if [ "$1" = a ]; then say alice; else say bob; fi; }
tokof() { eval "say \"\$TOKEN_$1\""; }
writer() { eval "say \"\$WRITER_$1\""; }
rootof() { eval "say \"\$TOKEN_${1}_root\""; }
# oid KIND NAME TENANT: the object's identity, read by the owner.
oid() { nx 0 get "$1" "$2" --tenant "$3" --field id; say "$OUT"; }
fig() { nx 0 status --field "$1"; say "$OUT"; }
# miss TOKEN ARGS...: the answer TOKEN gets for ARGS, which name nothing; it must be H0101.
MISS=""
miss() {
	local t=$1
	shift
	as "$t" any "$@"
	[ "$CODE" != 0 ] || fail "nextgen $* was answered: $OUT"
	need "error[H0101]" "nextgen $*, which names nothing"
	MISS=$OUT
}
# same WHAT: OUT must be the missing answer, MISS.
same() { [ "$OUT" = "$MISS" ] || fail "$1: \"$OUT\", not the answer for what does not exist: \"$MISS\""; }
# wapply TOKEN TENANT NAME JSON: apply a changeset; it must commit.
wapply() {
	put_json "$3" "$4" >/dev/null
	as "$1" 0 apply -f "$WORK/$3.json" --tenant "$2"
	need committed "apply $3 in $2"
}
wl() { printf '{"op":"put","kind":"workload","name":"%s","fields":{"image":"docker.io/library/busybox:1.37"%s}}' "$1" "${2:+,$2}"; }

step "S1 setup: the root's edge, and the same objects in a and in b"
printf '%s' "not-a-real-key" >"$WORK/s1-dns"
NEXTGEN_TOKEN=$TOKEN_root "$BIN" secret set dns --tenant root --dir "$D" <"$WORK/s1-dns" >"$WORK/s1-dns.out" 2>&1 || fail "secret set dns: $(cat "$WORK/s1-dns.out")"
wapply "$TOKEN_root" root s1-edge '{"changes":[{"op":"put","kind":"gateway","name":"edge","fields":{"node":"'"$NODE"'","address":"192.0.2.10"}},{"op":"put","kind":"domain","name":"d","fields":{"domain":"d.example.com","dns":"rfc2136","dns_server":"127.0.0.1:1","dns_key_name":"k","credential":"dns"}}]}'
for X in a b; do
	wapply "$(writer "$X")" "$X" "s1-objects-$X" '{"changes":[
	{"op":"put","kind":"volume","name":"s1-data","fields":{"class":"pinned","size":"64Mi"}},
	{"op":"put","kind":"volume","name":"s1-spare","fields":{"class":"pinned","size":"64Mi"}},
	{"op":"put","kind":"volume","name":"s1-vol-'"$X"'","fields":{"class":"pinned","size":"64Mi"}},
	'"$(wl s1-web '"ports":[{"port":8080}],"mounts":[{"volume":"s1-data","path":"/data"}]')"',
	'"$(wl "s1-log-$X")"',
	'"$(wl s1-crash)"',
	{"op":"put","kind":"kind","name":"s1kind'"$X"'","fields":{"class":"declared","fields":[{"name":"note","type":{"base":"string","max_len":64},"default":"","effect":"live"}]}},
	{"op":"put","kind":"route","name":"s1-web","fields":{"host":"s1-'"$X"'.d.example.com","to":"s1-web","port":8080,"who":"public","gateway":"edge"}}]}'
	say "$X: the objects committed, written by $(person "$X")"
done
LAST=$(index)
for X in a b; do
	end=$((SECONDS + 60))
	until as "$TOKEN_root" any logs workload "s1-log-$X" --tenant "$X" --tail 2 && has "line "; do
		[ "$SECONDS" -ge "$end" ] && fail "s1-log-$X printed no line in 60 s: $OUT"
		sleep 0.5
	done
	end=$((SECONDS + 60))
	until nx 0 list diagnosis --tenant "$X" && has "s1-crash/0"; do
		[ "$SECONDS" -ge "$end" ] && fail "no diagnosis for s1-crash in $X after 60 s: $OUT"
		sleep 0.5
	done
done
say "s1-log-a and s1-log-b print; s1-crash has a diagnosis in each tenant; the store's last index $LAST"

step "S1.1 Objects, history, diff, referrers and kinds of the other tenant"
for X in a b; do
	Y=$(other "$X") T=$(tokof "$X")
	IDX=$(oid workload s1-web "$X") IDY=$(oid workload s1-web "$Y")
	miss "$T" get workload s1-nosuch --tenant "$Y"
	as "$T" any get workload s1-web --tenant "$Y"
	same "$X's token, get workload s1-web in $Y"
	as "$T" any get workload s1-web --tenant s1-nosuch
	same "$X's token, get in a tenant that does not exist"
	as "$T" any get --id "$IDY"
	same "$X's token, get --id of $Y's s1-web"
	as "$T" any get --id "$("$BIN" id)"
	same "$X's token, get --id of a new identity"
	as "$T" any list workload --tenant "$Y"
	same "$X's token, list workload in $Y"
	as "$T" any history --id "$IDY"
	same "$X's token, history of $Y's s1-web"
	as "$T" any diff --tenant "$Y" --from "$FIRST" --to "$LAST"
	same "$X's token, diff of $Y"
	as "$T" any referrers workload s1-web --tenant "$Y"
	same "$X's token, referrers of $Y's s1-web by name"
	as "$T" any referrers --id "$IDY"
	same "$X's token, referrers of $Y's s1-web by identity"
	as "$T" any get kind "s1kind$Y" --tenant "$Y"
	same "$X's token, get kind s1kind$Y in $Y"
	as "$T" any types --tenant "$Y" --out "$WORK/s1-types-$X-$Y"
	same "$X's token, types of $Y"
	[ -e "$WORK/s1-types-$X-$Y/kinds.d.ts" ] && fail "types of $Y with $X's token wrote kinds.d.ts"
	say "$X's token, for $Y's objects by name and by identity (get, list, history, diff, referrers, kind, types): \"$MISS\", as for what does not exist"
	as "$T" 0 get workload s1-web --tenant "$X" --field id
	[ "$OUT" = "$IDX" ] || fail "$X's token reads s1-web in $X as $OUT, the owner as $IDX"
	as "$T" 0 list workload --tenant "$X"
	need "s1-log-$X" "$X's list"
	lacks "s1-log-$Y" "$X's list"
	as "$T" 0 history --id "$IDX"
	need "by $(person "$X")" "$X's history of s1-web"
	as "$T" 0 diff --tenant "$X" --from "$FIRST" --to "$LAST"
	need "s1-log-$X" "$X's diff"
	lacks "s1-log-$Y" "$X's diff"
	lacks "s1kind$Y" "$X's diff"
	as "$T" 0 referrers workload s1-web --tenant "$X"
	need "route s1-web" "$X's referrers of s1-web"
	as "$T" 0 types --tenant "$X" --out "$WORK/s1-types-$X"
	grep -qi "s1kind$X" "$WORK/s1-types-$X/kinds.d.ts" || fail "$X's types lack its kind s1kind$X"
	grep -qi "s1kind$Y" "$WORK/s1-types-$X/kinds.d.ts" && fail "$X's types hold $Y's kind s1kind$Y"
	say "$X's token reads its own: s1-web by name, its list, history (by $(person "$X")), diff, referrers and types, none naming s1-log-$Y or s1kind$Y"
done
pass S1.1 "a's token and b's token each read their own tenant's objects, history, diff, referrers and kinds, and get H0101 for the other's, by name and by identity, the same answer as for what does not exist"

step "S1.2 Output of the other tenant"
for X in a b; do
	Y=$(other "$X") T=$(tokof "$X")
	as "$T" 0 logs workload "s1-log-$X" --tenant "$X" --tail 3
	need "line " "$X's own output"
	need "workload s1-log-$X in root/$X" "$X's own output"
	R0=$(fig output_requests)
	miss "$T" logs workload s1-log-nosuch --tenant "$Y"
	as "$T" any logs workload "s1-log-$Y" --tenant "$Y"
	same "$X's token, logs of $Y's s1-log-$Y"
	lacks "line " "$X's token, logs of $Y's workload"
	R1=$(fig output_requests)
	[ "$R1" = "$R0" ] || fail "$X's refused requests reached the node: output_requests $R0, then $R1"
	say "$X's token reads s1-log-$X's lines; for s1-log-$Y: \"$MISS\"; output_requests $R0 before and after: the node was not asked"
done
pass S1.2 "each tenant's token reads its own workload's output and gets H0101 for the other's, and the node is not asked"

step "S1.3 Usage of the other tenant"
for X in a b; do
	Y=$(other "$X") T=$(tokof "$X")
	as "$T" 0 usage --tenant "$X"
	need "usage of root/$X" "$X's usage"
	need "$(person "$X"):" "$X's usage"
	lacks "$(person "$Y")" "$X's usage"
	lacks "root/$Y" "$X's usage"
	miss "$T" usage --tenant s1-nosuch
	as "$T" any usage --tenant "$Y"
	same "$X's token, usage of $Y"
	say "$X's token reads root/$X's usage, which names $(person "$X") and nothing of $Y; for $Y: \"$MISS\""
done
nx 0 usage --tenant root
need "tenant root/a" "the root's usage"
need "tenant root/b" "the root's usage"
pass S1.3 "each tenant's token reads its own usage, naming none of the other's actors, and gets H0101 for the other's; the root reads both"

step "S1.4 Diagnoses and outcomes of the other tenant"
for X in a b; do
	Y=$(other "$X") T=$(tokof "$X")
	nx 0 list diagnosis --tenant "$Y"
	DY=$(say "$OUT" | awk '$1 == "s1-crash/0" { print $2; exit }')
	[ -n "$DY" ] || fail "no diagnosis s1-crash/0 in $Y: $OUT"
	as "$T" 0 list diagnosis --tenant "$X"
	need "s1-crash/0" "$X's diagnoses"
	as "$T" 0 list outcome --tenant "$X"
	need "s1-web" "$X's outcomes"
	miss "$T" list diagnosis --tenant s1-nosuch
	as "$T" any list diagnosis --tenant "$Y"
	same "$X's token, list diagnosis in $Y"
	as "$T" any list outcome --tenant "$Y"
	same "$X's token, list outcome in $Y"
	as "$T" any get --id "$DY"
	same "$X's token, get --id of $Y's diagnosis"
	say "$X's token lists its diagnosis s1-crash/0 and its outcomes; for $Y's, by list and by identity: \"$MISS\""
done
pass S1.4 "each tenant's token lists its own diagnoses and outcomes and gets H0101 for the other's, by list and by identity"

step "S1.5 Status, controllers, waits and nodes: the cluster's own"
for X in a b; do
	T=$(tokof "$X")
	for c in status controllers waits "node $NODE"; do
		as "$T" any $c
		[ "$CODE" != 0 ] || fail "$X's token was answered $c: $OUT"
		need "error[A0101]" "$X's token, $c"
	done
	say "$X's token: status, controllers, waits and node $NODE each refused A0101"
done
for c in status controllers waits "node $NODE"; do nx 0 $c; done
pass S1.5 "status, controllers, waits and a node are refused A0101 to each tenant's token and read by the root"

step "S1.6 An object the other actor wrote"
for X in a b; do
	Y=$(other "$X") R=$(rootof "$Y")
	put_json "s1-p0401-put-$X" "{\"changes\":[$(wl s1-web '"ports":[{"port":9090}]')]}" >/dev/null
	put_json "s1-p0401-del-$X" '{"changes":[{"op":"delete","kind":"workload","name":"s1-web"}]}' >/dev/null
	I0=$(index_still)
	for op in put del; do
		as "$R" 2 plan -f "$WORK/s1-p0401-$op-$X.json" --tenant "$X"
		need "error[P0401] s1-web: its writer is $(person "$X")" "$(person "$Y")'s plan ($op) of $X's s1-web"
		as "$R" any apply -f "$WORK/s1-p0401-$op-$X.json" --tenant "$X"
		[ "$CODE" != 0 ] || fail "$(person "$Y")'s apply ($op) of $X's s1-web committed: $OUT"
		need "error[P0401]" "$(person "$Y")'s apply ($op) of $X's s1-web"
	done
	I1=$(index)
	[ "$I1" = "$I0" ] || fail "the store's index moved from $I0 to $I1 over the refused applies"
	say "$(person "$Y"), admin on the root through another line, plans and applies a change and a delete of $X's s1-web: P0401, \"its writer is $(person "$X")\"; the index stays at $I0"
done
pass S1.6 "a change and a delete of an object the other tenant's person wrote are refused P0401 from both sides, at plan and at apply, and nothing commits"

step "S1.7 Volumes: a mount resolves in its own tenant"
for X in a b; do
	Y=$(other "$X") W=$(writer "$X") T=$(tokof "$X")
	VX=$(oid volume s1-spare "$X") VY=$(oid volume s1-spare "$Y")
	put_json "s1-thief-$X" "{\"changes\":[$(wl s1-thief "\"mounts\":[{\"volume\":\"s1-vol-$Y\",\"path\":\"/d\"}]")]}" >/dev/null
	as "$W" 2 plan -f "$WORK/s1-thief-$X.json" --tenant "$X"
	need "error[R0304] s1-thief.mounts[0].volume: s1-thief attaches volume s1-vol-$Y, which tenant root/$X does not have" "a mount of $Y's volume from $X"
	put_json "s1-mine-$X" "{\"changes\":[$(wl s1-mine '"mounts":[{"volume":"s1-spare","path":"/d"}]')]}" >/dev/null
	as "$W" 0 plan -f "$WORK/s1-mine-$X.json" --tenant "$X"
	need "s1-mine.mounts[0].volume -> s1-spare $VX" "a mount of s1-spare from $X"
	lacks "$VY" "a mount of s1-spare from $X"
	nx 0 referrers volume s1-data --tenant "$X"
	need "workload s1-web $(oid workload s1-web "$X")" "referrers of $X's s1-data"
	lacks "$(oid workload s1-web "$Y")" "referrers of $X's s1-data"
	as "$T" any volume replace s1-data --empty --tenant "$X" --plan
	[ "$CODE" != 0 ] || fail "$X's token was answered volume replace: $OUT"
	need "error[A0101]" "$X's token, volume replace"
	say "from $X: s1-vol-$Y is refused R0304; s1-spare, which both tenants hold, resolves to $X's own ($VX), and only $X's s1-web refers to $X's s1-data; volume replace with $X's token is refused A0101"
done
pass S1.7 "a mount of the other tenant's volume is refused R0304 from both sides, a volume name both tenants hold resolves to the tenant's own, and volume replace stays the root's"

step "S1.8 A host the other routes"
for X in a b; do
	Y=$(other "$X") W=$(writer "$X")
	put_json "s1-steal-$X" '{"changes":[{"op":"put","kind":"route","name":"s1-steal","fields":{"host":"s1-'"$Y"'.d.example.com","to":"s1-web","port":8080,"who":"public","gateway":"edge"}}]}' >/dev/null
	as "$W" 2 plan -f "$WORK/s1-steal-$X.json" --tenant "$X"
	need "error[R0203] s1-steal.host: s1-$Y.d.example.com is already routed by a route in another tenant" "$X's route to $Y's host"
	lacks "root/$Y/s1-web" "$X's route to $Y's host"
	put_json "s1-free-$X" '{"changes":[{"op":"put","kind":"route","name":"s1-free","fields":{"host":"s1-free-'"$X"'.d.example.com","to":"s1-web","port":8080,"who":"public","gateway":"edge"}}]}' >/dev/null
	as "$W" 0 plan -f "$WORK/s1-free-$X.json" --tenant "$X"
	say "from $X: s1-$Y.d.example.com is refused R0203, which says only that a route in another tenant holds it; a free host plans"
done
pass S1.8 "a host the other tenant routes is refused R0203 from both sides"

step "S1.9 A domain, a gateway and the identity provider"
for X in a b; do
	W=$(writer "$X")
	put_json "s1-root-$X" '{"changes":[{"op":"put","kind":"gateway","name":"s1-gw","fields":{"node":"'"$NODE"'","address":"192.0.2.11"}},{"op":"put","kind":"domain","name":"s1-dom","fields":{"domain":"s1-'"$X"'.example.org","dns":"rfc2136","dns_server":"127.0.0.1:1","dns_key_name":"k","credential":"dns"}},{"op":"put","kind":"identity_provider","name":"s1-idp","fields":{"issuer":"https://idp.example.org","client_id":"x","client_secret":"oidc"}}]}' >/dev/null
	as "$W" 2 plan -f "$WORK/s1-root-$X.json" --tenant "$X"
	need "error[P0209] s1-gw: a gateway lives in the root tenant" "a gateway in $X"
	need "error[P0209] s1-dom: a domain lives in the root tenant" "a domain in $X"
	need "error[P0209] s1-idp: an identity_provider lives in the root tenant" "an identity provider in $X"
	say "in $X: a gateway, a domain and an identity provider each refused P0209"
done
pass S1.9 "a gateway, a domain and an identity provider are refused P0209 in each tenant"

step "S1.10 An object's name"
IA=$(oid workload s1-web a) IB=$(oid workload s1-web b)
[ "$IA" != "$IB" ] || fail "s1-web in a and in b have one identity, $IA"
for X in a b; do
	Y=$(other "$X")
	nx 0 get workload s1-web --tenant "$X"
	wr=$(say "$OUT" | sed -n 's/^  writer  *\([^,]*\),.*/\1/p')
	[ "$wr" = "$(person "$X")" ] || fail "s1-web in $X has the writer \"$wr\", not $(person "$X")"
	nx 0 get workload s1-web --tenant "$Y"
	BEFORE=$OUT
	wapply "$(writer "$X")" "$X" "s1-name-$X" "{\"changes\":[$(wl s1-web "\"ports\":[{\"port\":8080}],\"mounts\":[{\"volume\":\"s1-data\",\"path\":\"/data\"}],\"env\":{\"CHANGED_IN\":\"$X\"}")]}"
	nx 0 get workload s1-web --tenant "$Y"
	[ "$OUT" = "$BEFORE" ] || fail "a change to s1-web in $X changed s1-web in $Y: before \"$BEFORE\", after \"$OUT\""
	nx 0 get workload s1-web --tenant "$X" --field env
	need "CHANGED_IN" "s1-web in $X after its change"
	say "s1-web in $X, written by $wr, changed; s1-web in $Y reads byte for byte as before"
done
pass S1.10 "the same name in a and in b is two objects, with two identities and two writers, and a change to one leaves the other as it was"

step "S1.11 A call to the other tenant's workload"
for X in a b; do
	Y=$(other "$X") W=$(writer "$X")
	put_json "s1-call-$X" "{\"changes\":[$(wl s1-call "\"calls\":[\"s1-log-$Y\"]")]}" >/dev/null
	as "$W" 0 plan -f "$WORK/s1-call-$X.json" --tenant "$X"
	need "s1-call.calls[0] -> s1-log-$Y (unresolved)" "a call from $X to $Y's workload"
	lacks "$(oid workload "s1-log-$Y" "$Y")" "a call from $X to $Y's workload"
	put_json "s1-call0-$X" "{\"changes\":[$(wl s1-call '"calls":["s1-nosuch"]')]}" >/dev/null
	as "$W" 0 plan -f "$WORK/s1-call0-$X.json" --tenant "$X"
	need "s1-call.calls[0] -> s1-nosuch (unresolved)" "a call to a workload that exists nowhere"
	put_json "s1-callp-$X" "{\"changes\":[$(wl s1-call "\"calls\":[\"root/$Y/s1-log-$Y\"]")]}" >/dev/null
	as "$W" 2 plan -f "$WORK/s1-callp-$X.json" --tenant "$X"
	need "error[P0106] s1-call.calls: the field \"calls\" [0] refers to \"root/$Y/s1-log-$Y\", which is not a valid workload name" "a call by tenant path"
	as "$W" 0 apply -f "$WORK/s1-call-$X.json" --tenant "$X"
	need committed "s1-call in $X"
	nx 0 referrers workload "s1-log-$Y" --tenant "$Y"
	lacks "s1-call" "the referrers of $Y's s1-log-$Y"
	wapply "$W" "$X" "s1-calldel-$X" '{"changes":[{"op":"delete","kind":"workload","name":"s1-call"}]}'
	say "from $X: a call to s1-log-$Y is unresolved, as one to a name that exists nowhere; root/$Y/s1-log-$Y is refused P0106; applied, $Y's s1-log-$Y gains no referrer"
done
pass S1.11 "a call to the other tenant's workload never resolves to it from either side: unresolved as a missing name, P0106 by path, and no referrer in the other tenant"

step "The reads' share, measured"
# a's get alone, then while b runs 32 loops of get and list. probe times each request in
# its own process, so the figure is the server's answer and the network, not a process start.
# It must write its objects first, so it runs with WRITER_a and WRITER_b.
probe_get() { sed -n 's/^get: count \([0-9]*\), median \([0-9.]*\) ms, p99 \([0-9.]*\) ms.*/\2 \3 \1/p'; }
as "$WRITER_a" 0 probe --tenant a --duration 10s --objects 4 --prefix s1-pa --write-every 10s --read-every 20ms
set -- $(say "$OUT" | probe_get)
[ $# = 3 ] || fail "probe printed no get line: $OUT"
ALONE=$1 ALONE99=$2 ALONEN=$3
# The 32 start 0.2 s apart: each puts its one workload first, and the fair queue lets one
# actor have 4 writes waiting (Q0101). All 32 run from 6.4 s to 18 s; a's probe from 7 s to 17 s.
PBS=""
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32; do
	NEXTGEN_TOKEN=$WRITER_b "$BIN" probe --tenant b --duration 18s --objects 1 --prefix "s1-pb$i" --write-every 18s --read-every 1ms --dir "$D" >"$WORK/s1-pb$i.out" 2>&1 &
	bgpid $!
	PBS="$PBS $!"
	sleep 0.2
done
sleep 0.6
as "$WRITER_a" 0 probe --tenant a --duration 10s --objects 4 --prefix s1-pa2 --write-every 10s --read-every 20ms
set -- $(say "$OUT" | probe_get)
[ $# = 3 ] || fail "probe printed no get line: $OUT"
LOADED=$1 LOADED99=$2 LOADEDN=$3
for p in $PBS; do wait "$p" || fail "a probe in b failed: $(cat "$WORK"/s1-pb*.out | grep -v '^probe' | head -3)"; done
BLISTS=$(cat "$WORK"/s1-pb*.out | sed -n 's/^list: count \([0-9]*\),.*/\1/p' | awk '{ s += $1 } END { print s + 0 }')
BERR=$(cat "$WORK"/s1-pb*.out | sed -n 's/^list: .* errors \([0-9]*\)$/\1/p' | awk '{ s += $1 } END { print s + 0 }')
say "a's get: median $ALONE ms (p99 $ALONE99 ms, $ALONEN gets) alone; median $LOADED ms (p99 $LOADED99 ms, $LOADEDN gets) while b ran $BLISTS lists from 32 loops of 18 s ($BERR errors)"
listed cp.reads "The control plane's share, reads: a budget for each read, four readers shared, no share for a tenant. Measured once on the laptop: a's get, median $ALONE ms alone and $LOADED ms while b runs 32 loops of get and list ($BLISTS lists)"

step "S1.12 Writes: one tenant over its write budget, the other applies"
budget() { wapply "$TOKEN_root" root "s1-budget-$1-$2" '{"changes":[{"op":"put","kind":"tenant","name":"'"$1"'","fields":{"description":"made by scripts/two-tenants.sh","write_budget":'"$2"'}}]}'; }
for X in a b; do
	Y=$(other "$X")
	budget "$Y" 600
	i=0
	while :; do
		put_json "s1-spend-$Y" "{\"changes\":[$(wl "s1-spend-$Y-$i")]}" >/dev/null
		as "$(writer "$Y")" any apply -f "$WORK/s1-spend-$Y.json" --tenant "$Y"
		has "error[Q0102]" && break
		need committed "a put in $Y"
		i=$((i + 1))
		[ $i -gt 20 ] && fail "$Y at 600 bytes a minute is still not refused after 20 puts"
	done
	need "error[Q0102] tenant root/$Y has spent its write budget" "$Y's refusal"
	REF=$(say "$OUT" | head -1)
	wapply "$(writer "$X")" "$X" "s1-budget-ok-$X" "{\"changes\":[$(wl "s1-while-$Y-spent")]}"
	budget "$Y" 0
	wapply "$(writer "$Y")" "$Y" "s1-budget-after-$Y" "{\"changes\":[$(wl "s1-after-$Y")]}"
	say "$Y at 600 bytes a minute: refused after $i puts: $REF"
	say "  $X applied while $Y was refused; $Y's budget set back to none, and $Y applies again"
done
pass S1.12 "a tenant over its write budget is refused Q0102 while the other applies, from both sides"
