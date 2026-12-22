#!/usr/bin/env bash
# a7.sh (WORKDIR set): attack 7. cut_off: replace-now through every door, on the raised store (its
# release 12 server is running): plan, apply, approve then apply --approval, apply --recover, a
# tenant's token, a batch with a good change beside it, a workload carried forward and then
# edited, with a mount and without, and values near the enum's. After each: the index, and
# every workload's cut_off.
W=${WORKDIR:?set WORKDIR to the work folder the setup made}
. "$(dirname "$0")/lib.sh"
. "$(dirname "$0")/scn.sh"
TOKEN_owner=$(cat "$W/token.owner")
D=$W/main CLI=$B12
# The backups controller writes every few seconds on this store, so "nothing written" is read
# from the workloads themselves: every workload's revision and cut_off, in a and b.
snap() {
	local t w
	for t in a b; do
		nx list workload --tenant "$t"
		say "$OUT" | awk -v t=$t '{print t, $1, $2, $3, $4}'
		for w in $(say "$OUT" | awk '{print $1}'); do nx get workload "$w" --tenant "$t" --field cut_off; say "$t $w cut_off=$OUT"; done
	done
}
S0=$(snap)
say "before: $(say "$S0" | grep -c 'cut_off=stay') workloads read cut_off stay, $(say "$S0" | grep 'cut_off=' | grep -vc 'cut_off=stay') read anything else"
try() { # try LABEL WANTCODE ARGS...: run it, show exit and the error line, and whether any workload changed
	local label=$1 want=$2 s1; shift 2
	nx "$@"
	s1=$(snap)
	say "$(printf '%-58s' "$label") exit $CODE  $(say "$OUT" | grep -E 'error\[|refused|denied|forbidden|bad request|committed|approval' | head -2 | cut -c1-150 | tr '\n' '|')"
	case "$OUT" in *"$want"*) ;; *) say "    !! WANTED $want: $(say "$OUT" | head -4 | cut -c1-300)" ;; esac
	[ "$s1" = "$S0" ] || { say "    !! A WORKLOAD CHANGED:"; diff <(say "$S0") <(say "$s1") | head -6; S0=$s1; }
}
wl() { # wl NAME EXTRA: a put of a workload
	put workload "$1" '{"image":"'$IMG'","ports":[{"port":8080}]'"$2"'}'
}
M=',"mounts":[{"volume":"data","path":"/data"}]'
ch "$(wl nw ',"cut_off":"replace-now"')"; cp "$W/c.json" "$W/rn.json"
ch "$(wl nwm ',"cut_off":"replace-now"'"$M")"; cp "$W/c.json" "$W/rnm.json"
try "plan, new workload, no mount" P0525 plan -f "$W/rn.json" --tenant a
try "apply, new workload, no mount" P0525 apply -f "$W/rn.json" --tenant a --no-wait
try "plan, new workload, with a mount" P0108 plan -f "$W/rnm.json" --tenant a
try "apply, new workload, with a mount" P0108 apply -f "$W/rnm.json" --tenant a --no-wait
try "apply --recover, new workload" P0525 apply -f "$W/rn.json" --tenant a --recover --no-wait
try "approve, new workload" P0525 approve -f "$W/rn.json" --tenant a
AP=$(say "$OUT" | grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -1)
[ -n "$AP" ] && try "apply --approval of it" P0525 apply --approval "$AP" --tenant a --no-wait
TOKEN=$(cat "$W/token.ten")
try "a tenant's token: plan" P0525 plan -f "$W/rn.json" --tenant a
try "a tenant's token: apply" P0525 apply -f "$W/rn.json" --tenant a --no-wait
try "a tenant's token: apply, with a mount" P0108 apply -f "$W/rnm.json" --tenant a --no-wait
try "a tenant's token: approve" P0525 approve -f "$W/rn.json" --tenant a
unset TOKEN
ch "$(wl good ''),$(wl nw ',"cut_off":"replace-now"')"
try "a batch: a good workload beside it" P0525 apply -f "$W/c.json" --tenant a --no-wait
nx get workload good --tenant a; say "    workload good after the refused batch: exit $CODE $(say "$OUT" | head -1 | cut -c1-80)"
# carried workloads, edited: w1 has no mount (512Mi), web mounts data, heldv is held with a mount, f1 has files
ch "$(put workload w1 '{"image":"'$IMG'","ports":[{"port":8080}],"memory":"512Mi","cut_off":"replace-now"}')"
try "carried w1 (no mount) edited to replace-now: plan" P0525 plan -f "$W/c.json" --tenant a
try "carried w1 (no mount) edited to replace-now: apply" P0525 apply -f "$W/c.json" --tenant a --no-wait
ch "$(put workload web '{"image":"'$IMG'","user":"1000","ports":[{"port":8080}],"env":{"MODE":"one"},"secrets":[{"secret":"app","path":"/run/secrets/app"}],"mounts":[{"volume":"data","path":"/data"}],"cut_off":"replace-now"}')"
try "carried web (a mount) edited to replace-now: apply" P0108 apply -f "$W/c.json" --tenant a --no-wait
ch "$(put workload heldv '{"image":"'$IMG'","ports":[{"port":8080}],"mounts":[{"volume":"hv","path":"/hv"}],"hold":"recovering","cut_off":"replace-now"}')"
try "carried heldv (held, a mount) edited: apply" P0108 apply -f "$W/c.json" --tenant a --no-wait
ch "$(put workload xb '{"image":"'$IMG'","ports":[{"port":8080}],"files":[{"path":"/etc/shared.conf","text":"shared = yes\nthe same bytes in two workloads and two tenants\n"}],"cut_off":"replace-now"}')"
try "carried xb (files, tenant b) edited: apply" P0525 apply -f "$W/c.json" --tenant b --no-wait
# a mount dropped and replace-now set in one change: the pending object has no mount
ch "$(put workload web '{"image":"'$IMG'","user":"1000","ports":[{"port":8080}],"env":{"MODE":"one"},"cut_off":"replace-now"}')"
try "carried web, its mount dropped and replace-now set: plan" P0525 plan -f "$W/c.json" --tenant a
# values near the enum's
for v in '"Replace-now"' '"replace_now"' '"replace-now "' '""' 'null' '1' '["replace-now"]'; do
	ch "$(wl nv ',"cut_off":'"$v")"
	try "apply cut_off $v" "" apply -f "$W/c.json" --tenant a --no-wait
done
nx get workload nv --tenant a --field cut_off; say "    workload nv now: exit $CODE cut_off \"$OUT\""
# what is allowed: stay, said or left out; on a carried workload, with a mount and without
say "--- allowed"
ch "$(put workload w3 '{"image":"'$IMG'","ports":[{"port":8080}],"memory":"256Mi","cut_off":"stay"}')"
nx plan -f "$W/c.json" --tenant a; say "plan of carried w3 with cut_off stay, nothing else changed: exit $CODE: $(say "$OUT" | tail -4 | cut -c1-200 | tr '\n' '|')"
nx apply -f "$W/c.json" --tenant a --no-wait; say "apply: exit $CODE: $(say "$OUT" | tail -2 | cut -c1-200 | tr '\n' '|')"
ch "$(put workload w1 '{"image":"'$IMG'","ports":[{"port":8080}],"memory":"512Mi","env":{"X":"1"}}')"
nx apply -f "$W/c.json" --tenant a --no-wait; say "carried w1 edited (env), cut_off left out: exit $CODE: $(say "$OUT" | tail -1 | cut -c1-160)"
ch "$(put workload slow '{"image":"'$IMG'","ports":[{"port":8080}],"mounts":[{"volume":"slow","path":"/slow"}],"cut_off":"stay","env":{"X":"1"}}')"
nx apply -f "$W/c.json" --tenant a --no-wait; say "carried slow (a mount) edited with cut_off stay: exit $CODE: $(say "$OUT" | tail -1 | cut -c1-160)"
sleep 3
S1=$(snap)
say "after: $(say "$S1" | grep -c 'cut_off=stay') workloads read cut_off stay, $(say "$S1" | grep 'cut_off=' | grep -vc 'cut_off=stay') read anything else"
diff <(say "$S0") <(say "$S1") | cut -c1-200
for w in w1 w3 slow; do nx get workload $w --tenant a; say "$w: $(say "$OUT" | grep -E '^  kind|^  rev|cut_off' | tr '\n' '|' | cut -c1-260)"; say "   instance $(vf $w instance.state) generation $(vf $w instance.generation) on $(vf $w instance.node)"; done
