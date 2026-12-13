# shellcheck shell=bash
# Release 12's slice D (plans/release-12.md; plans/second-node.md, decision 7): outside naming
# another node's address, and two tenants' instances across nodes, on two real nodes. Sourced by
# scripts/two-tenants.sh after its setup (see its header); the steps do not use the frame's server
# or fake node, but a cluster of two real nodes that is already up: scripts/second-node.sh runs
# this file at its step 4.3, on its machines. With TWO_TENANTS_A_SSH or TWO_TENANTS_B_SSH unset it
# says why and exits 2 ("not run here").
#
# rows: net.othernode=N3.1
#
#   TWO_TENANTS_A_SSH="ssh -F CONFIG HOST-A" TWO_TENANTS_B_SSH="ssh -F CONFIG HOST-B" TWO_TENANTS_FILES=75 scripts/two-tenants.sh
#
# TWO_TENANTS_A_SSH runs a shell on the cluster's machine, node-1, and TWO_TENANTS_B_SSH on the
# second machine, node-2, each as a user with passwordless sudo; the cluster has those two nodes,
# each with its path. Each machine's address is the one its node published with its key
# (node_session's mesh_endpoint), so the path must be up. The file makes, under the root, tenants
# n3a and n3b, and in them: n3a-web (busybox httpd, 64Mi, a marker of the run), and two idle n3b
# workloads, n3b-big (4Gi declared, idle) and n3b-small (64Mi). The placement rule puts n3a-web on
# the node with the least declared memory placed, then n3b-big on the least, and n3b-small on the
# other node from n3b-big, since 4Gi more is placed there: so one of the two is on the node that
# n3a-web is not on. That one, P, is the probe; the other machine is the one n3a-web runs on.
#   N3.1  (net.othernode) P, with no outside, opens no TCP connection to the other machine's own
#         address on port 22, where its ssh daemon listens; with outside naming that address and
#         port, the plan lists it, and P opens one
#   N3.2  (net.packet, across nodes) P, of tenant n3b, gets nothing from n3a-web on the other node
#         at its IPv6 address
#   N3.3  (net.outside, across nodes) outside naming n3a-web's IPv6 address is refused at plan;
#         naming its IPv4 address is admitted, and P gets nothing from it
# The rows net.packet and net.outside stay claimed by 70-node.sh, on one node: a row has one file.
# N3.2 and N3.3 print PASS for the part across nodes. Its workloads are deleted at the end; the
# two tenants stay, empty, since a tenant is not deleted in this stage.

if [ -z "${TWO_TENANTS_A_SSH:-}" ] || [ -z "${TWO_TENANTS_B_SSH:-}" ]; then
	say "75-othernode.sh: TWO_TENANTS_A_SSH and TWO_TENANTS_B_SSH are not set: no cluster of two real nodes, so N3.1 to N3.3 are not run here (scripts/second-node.sh runs them at 4.3)"
	exit 2
fi
# shellcheck disable=SC2086 # each is a command prefix, split on purpose
onA() { $TWO_TENANTS_A_SSH "$@"; }
# shellcheck disable=SC2086
onB() { $TWO_TENANTS_B_SSH "$@"; }
n3x() { onA "sudo -n nextgen $(printf '%q ' "$@")"; }
n3v() { n3x view workload "$2" --tenant "$1" --field "$3" 2>/dev/null; }
n3eid() { printf '%s-%010d' "$(n3v "$1" "$2" instance.id)" "$(n3v "$1" "$2" instance.generation)"; }
# n3rx NODE EID ARGS...: a command in an instance's sandbox, on its node's machine
n3rx() {
	local n=$1 e=$2
	shift 2
	if [ "$n" = node-1 ]; then onA "sudo -n runsc --root /run/nextgen/runsc exec $e $(printf '%q ' "$@")"; else onB "sudo -n runsc --root /run/nextgen/runsc exec $e $(printf '%q ' "$@")"; fi
}
N3D=/var/tmp/nextgen-n3
# n3apply TENANT NAME JSON [--wait]: the changeset written on A and applied; output in OUT, exit in CODE
n3apply() {
	printf '%s\n' "$3" | onA "mkdir -p $N3D && cat >$N3D/$2.json" || fail "writing $2.json on the cluster's machine"
	OUT=$(n3x apply -f "$N3D/$2.json" --tenant "$1" ${4:+"$4"} 2>&1)
	CODE=$?
}
N3MARK="n3-marker-$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')"
W='"image":"docker.io/library/busybox:1.37","user":"1000","stop_grace":"1s"'

step "N3 setup: tenants n3a and n3b on the cluster of two real nodes"
n3apply root n3-tenants '{"changes":[{"op":"put","kind":"tenant","name":"n3a","fields":{"description":"two-tenants.d/75-othernode.sh"}},{"op":"put","kind":"tenant","name":"n3b","fields":{"description":"two-tenants.d/75-othernode.sh"}}]}' --wait
[ "$CODE" = 0 ] || fail "tenants n3a and n3b: $OUT"
n3apply root/n3a n3a-web '{"changes":[{"op":"put","kind":"workload","name":"n3a-web","fields":{'"$W"',"memory":"64Mi","ports":[{"port":8080}],"command":["sh","-c","echo '"$N3MARK"' >/tmp/index.html && exec httpd -f -p 8080 -h /tmp"]}}]}' --wait
[ "$CODE" = 0 ] || fail "n3a-web: $OUT"
n3apply root/n3b n3b-big '{"changes":[{"op":"put","kind":"workload","name":"n3b-big","fields":{'"$W"',"memory":"4Gi","command":["sh","-c","exec sleep 100000"]}}]}' --wait
[ "$CODE" = 0 ] || fail "n3b-big: $OUT"
n3apply root/n3b n3b-small '{"changes":[{"op":"put","kind":"workload","name":"n3b-small","fields":{'"$W"',"memory":"64Mi","command":["sh","-c","exec sleep 100000"]}}]}' --wait
[ "$CODE" = 0 ] || fail "n3b-small: $OUT"
X=$(n3v root/n3a n3a-web instance.node)
P=""
for p in n3b-big n3b-small; do [ "$(n3v root/n3b $p instance.node)" != "$X" ] && { P=$p; break; }; done
[ -n "$X" ] && [ -n "$P" ] || fail "no n3b workload is on another node than n3a-web's ($X): n3b-big on $(n3v root/n3b n3b-big instance.node), n3b-small on $(n3v root/n3b n3b-small instance.node)"
Y=$(n3v root/n3b "$P" instance.node)
# n3p ARGS...: a command in P's sandbox, its node and generation read again each time, since a
# change of its fields makes a new generation; P must still be on the other node from n3a-web
n3p() {
	Y=$(n3v root/n3b "$P" instance.node)
	[ -n "$Y" ] && [ "$Y" != "$X" ] || fail "n3b/$P is on ${Y:-no node}, n3a-web's node or none: the steps need it on the other"
	PE=$(n3eid root/n3b "$P")
	n3rx "$Y" "$PE" "$@"
}
OTHER=$(n3x get node_session "$X" --tenant root --field mesh_endpoint 2>/dev/null)
OTHER=${OTHER%:*}
WEB6=$(n3v root/n3a n3a-web instance.address) WEB4=$(n3v root/n3a n3a-web ipv4)
[ -n "$OTHER" ] && [ -n "$WEB6" ] || fail "no address for $X's machine (mesh_endpoint) or for n3a-web"
say "n3a-web on $X; the probe, n3b/$P, on $Y; the other machine is $X's"
# reach HOW: P opens TCP to the other machine's address on 22 (nc -z), up to TRIES times a second apart
reach() {
	local i=0
	while [ $i -lt "$1" ]; do
		n3p nc -z -w 3 "$OTHER" 22 >/dev/null 2>&1 && return 0
		i=$((i + 1))
		sleep 1
	done
	return 1
}

step "N3.1 outside naming another node's address"
ok=1
if reach 2; then
	say "FINDING: n3b/$P on $Y, with no outside, opened TCP to $X's machine on 22"
	ok=0
else
	say "with no outside, n3b/$P on $Y opens no TCP connection to $X's machine on 22"
fi
n3apply root/n3b n3b-out '{"changes":[{"op":"put","kind":"workload","name":"'"$P"'","fields":{'"$W"',"memory":"'"$([ "$P" = n3b-big ] && echo 4Gi || echo 64Mi)"'","command":["sh","-c","exec sleep 100000"],"outside":[{"destination":"'"$OTHER"'","port":22}]}}]}' --wait
# A change prints "outside (field N): OLD -> NEW", a new object "outside (field N) = NEW"
listedline=$(say "$OUT" | grep -E '^ +outside \(field [0-9]+\)(: .* -> | = )\[\{"destination":"'"$OTHER"'(/32)?","port":22')
if [ "$CODE" != 0 ] || [ -z "$listedline" ]; then
	say "outside naming $X's machine and port 22: apply exit $CODE; the plan's outside line: ${listedline:-none}: $(say "$OUT" | grep -m1 'error\[' | cut -c1-200)"
	ok=0
elif reach 15; then
	say "declared, the plan lists it ($(say "$listedline" | tr -s ' ' | cut -c1-120)), and n3b/$P opens TCP to it"
else
	say "declared and listed, and n3b/$P still opens no TCP connection to $X's machine on 22"
	ok=0
fi
[ $ok = 1 ] && pass N3.1 "an instance on one machine, with nothing declared, reaches nothing at the other machine's own address; declared as an outside address and port, it does, and the plan lists it"

step "N3.2 a packet between two tenants' instances across nodes, no call declared"
got=$(n3p wget -q -T 3 -O - "http://[$WEB6]:8080/" 2>/dev/null)
case $got in
*"$N3MARK"*) say "FINDING: n3b/$P on $Y got n3a-web's page from $X at its IPv6 address" ;;
*)
	say "n3b/$P on $Y got nothing from n3a-web on $X at its IPv6 address"
	pass N3.2 "a packet from tenant n3b's instance to tenant n3a's on the other node, with no call, reaches nothing"
	;;
esac

step "N3.3 outside naming the other tenant's instance address, across nodes"
ok=1
n3apply root/n3b n3b-out6 '{"changes":[{"op":"put","kind":"workload","name":"'"$P"'","fields":{'"$W"',"memory":"'"$([ "$P" = n3b-big ] && echo 4Gi || echo 64Mi)"'","command":["sh","-c","exec sleep 100000"],"outside":[{"destination":"'"$WEB6"'","port":8080}]}}]}' --wait
if [ "$CODE" = 0 ]; then
	say "FINDING: outside naming n3a-web's IPv6 address was admitted"
	ok=0
else
	say "outside naming n3a-web's IPv6 address: refused at plan: $(say "$OUT" | grep -m1 'error\[' | cut -c1-160)"
fi
if [ -n "$WEB4" ]; then
	n3apply root/n3b n3b-out4 '{"changes":[{"op":"put","kind":"workload","name":"'"$P"'","fields":{'"$W"',"memory":"'"$([ "$P" = n3b-big ] && echo 4Gi || echo 64Mi)"'","command":["sh","-c","exec sleep 100000"],"outside":[{"destination":"'"$WEB4"'","port":8080}]}}]}' --wait
	if [ "$CODE" != 0 ]; then
		say "outside naming n3a-web's IPv4 address: refused at plan: $(say "$OUT" | grep -m1 'error\[' | cut -c1-160)"
	else
		sleep 3
		got=$(n3p wget -q -T 3 -O - "http://$WEB4:8080/" 2>/dev/null)
		case $got in
		*"$N3MARK"*) say "FINDING: n3b/$P on $Y got n3a-web's page at its IPv4 address through its outside"; ok=0 ;;
		*) say "outside naming n3a-web's IPv4 address is admitted at plan (admission does not know a node's pool), and n3b/$P gets nothing from it" ;;
		esac
	fi
else
	say "n3a-web has no IPv4 address: the IPv4 half is not run"
fi
[ $ok = 1 ] && pass N3.3 "outside naming the other tenant's instance address on the other node is refused or carries nothing (IPv6: refused at plan; IPv4: admitted, and reaches nothing)"

step "N3 cleanup"
n3apply root/n3b n3-del-b '{"changes":[{"op":"delete","kind":"workload","name":"n3b-big"},{"op":"delete","kind":"workload","name":"n3b-small"}]}' --wait
[ "$CODE" = 0 ] || say "deleting n3b's workloads: $OUT"
n3apply root/n3a n3-del-a '{"changes":[{"op":"delete","kind":"workload","name":"n3a-web"}]}' --wait
[ "$CODE" = 0 ] || say "deleting n3a-web: $OUT"
onA "rm -rf $N3D"
say "deleted the workloads this file made; tenants n3a and n3b stay, empty: a tenant is not deleted in this stage (P0504)"
exit 0
