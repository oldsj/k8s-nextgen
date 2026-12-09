#!/bin/bash
# Typed references, slice 3: the bound on a changeset's hints (plans/typed-references.md,
# "Build log: slice 3", fix 1; "What an independent verifier should attack", item 6). Each
# case prints HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/typed-refs-slice3-hints.sh
#   DEPTH=64 N=200 ...
#
# B1. Ten routes in root/demo, each naming a missing gateway mN that is a volume in the root:
#     ten R0206 lines; the first eight carry their own name's hint; the ninth carries the one
#     line about hints left out; the tenth none.
# B2. The cache: two routes naming one missing name both carry its hint; a name missing as a
#     gateway and as a secret is two names; one name missing in two of a workload's fields
#     (a mount and a secret) and in two records.
# B3. In a tenant DEPTH deep, N routes naming N missing gateways in one changeset: plan and
#     apply are refused with N R0206 lines, inside the read budget, and timed; the baseline
#     is N routes naming a gateway that exists. A one-volume apply in another tenant is timed
#     while the refused apply runs.
. "$(dirname "$0")/typed-refs-slice2-common.sh"
DEPTH=${DEPTH:-64}
N=${N:-200}
now() { python3 -I -c 'import time; print(int(time.time()*1000))'; }
GW='{"node": "n1", "address": "192.0.2.10"}'
DOM='{"domain": "home.example.com", "dns": "rfc2136", "dns_server": "127.0.0.1:1", "dns_key_name": "k", "credential": "dns"}'
RT() { printf '{"host": "%s.home.example.com", "to": "page", "port": 8080, "who": "public"%s}' "$1" "${2:+, \"gateway\": \"$2\"}"; }
PAGE="{$IMG, \"ports\": [{\"port\": 8080}]}"

start "$W/h" || exit 2
secretset dns root k
vols=""
for i in $(seq 1 10); do vols="$vols${vols:+, }$(P volume "m$i" "$V")"; done
cs root "$(P gateway edge "$GW")" "$(P domain home "$DOM")" "$(P volume dup "$V")" "$(P volume two "$V")" "$(P tenant demo '{"description": "d"}')" "$vols"
committed || { say "setup refused: $OUT"; exit 2; }
cs root/demo "$(P workload page "$PAGE")" "$(P volume both "$V")"
committed || { say "setup demo refused: $OUT"; exit 2; }

say "== B1: ten missing gateway names"
list=""
for i in $(seq 1 10); do list="$list${list:+,}$(P route "r$i" "$(RT "r$i" "m$i")")"; done
csplan root/demo "$list"
nref=$(say "$OUT" | grep -c 'error\[R0206\]')
[ "$nref" = 10 ] && held "B1a ten R0206 lines" || bad "B1a $nref R0206 lines: $(say "$OUT" | head -5 | tr '\n' '|')"
# Each route's block: from its R0206 line to the next error line.
block() { say "$OUT" | awk -v r="error[R0206] $1.gateway" 'index($0, r) == 1 {on=1; print; next} /^error\[/ {on=0} on'; }
good=0
for i in $(seq 1 8); do
	b=$(block "r$i")
	case $b in *"  m$i is a volume in root, not a gateway"*) good=$((good + 1)) ;; *) note "r$i's block: $(say "$b" | tr '\n' '|')" ;; esac
done
[ "$good" = 8 ] && held "B1b the first eight carry their own name's hint" || bad "B1b only $good of the first eight carry their own hint"
b9=$(block r9)
b10=$(block r10)
n9=$(say "$OUT" | grep -c 'hints are given for the first 8 missing names of a changeset; the hints for the rest were left out')
case $b9 in *"hints are given for the first 8 missing names"*) c9=1 ;; *) c9=0 ;; esac
case "$b9$b10" in *"is a volume in root"*) h910=1 ;; *) h910=0 ;; esac
[ "$c9" = 1 ] && [ "$n9" = 1 ] && [ "$h910" = 0 ] && held "B1c the ninth carries the one line about hints left out; the ninth and tenth no hint" ||
	bad "B1c ninth: $(say "$b9" | tr '\n' '|'); tenth: $(say "$b10" | tr '\n' '|'); cap lines $n9"
note "r9: $(say "$b9" | tr '\n' '|')"

say "== B2: the cache"
csplan root/demo "$(P route d1 "$(RT d1 dup)")" "$(P route d2 "$(RT d2 dup)")"
n=$(say "$OUT" | grep -c '  dup is a volume in root, not a gateway')
[ "$n" = 2 ] && held "B2a two routes naming one missing name both carry its hint" || bad "B2a $n hint lines: $(say "$OUT" | grep -A3 'error\[' | tr '\n' '|')"
# both: a volume in root/demo. As a gateway it is missing (a hint naming root/demo's volume);
# as a secret it is missing (the same volume, other words).
csplan root/demo "$(P route b1 "$(RT b1 both)")" "$(P workload wb "{$IMG, \"secrets\": [{\"secret\": \"both\", \"field\": \"value\", \"path\": \"/run/secrets/b\"}]}")"
has '  both is a volume, not a gateway' && has '  both is a volume, not a secret' && held "B2b a name missing as a gateway and as a secret gets each kind's hint" ||
	bad "B2b: $(say "$OUT" | grep -A3 'error\[' | tr '\n' '|')"
# One name missing in two fields of one workload, and in two records: nn is nothing anywhere;
# two is a volume in the root only.
csplan root/demo "$(P workload wn "{$IMG, \"mounts\": [{\"volume\": \"nn\", \"path\": \"/a\"}, {\"volume\": \"nn\", \"path\": \"/b\"}], \"secrets\": [{\"secret\": \"nn\", \"field\": \"value\", \"path\": \"/run/secrets/a\"}, {\"secret\": \"two\", \"field\": \"value\", \"path\": \"/run/secrets/b\"}]}")"
note "one workload, nn missing in two mounts and a secret, two missing as a secret: $(say "$OUT" | grep -E '^error|^  ' | grep -v help | tr '\n' '|')"
# The second mount of nn is refused as attached twice (P0104), not R0304: still refused.
nv=$(say "$OUT" | grep -cE 'error\[(R0304|P0104)\] wn.mounts\[[01]\].volume')
ns=$(say "$OUT" | grep -c 'error\[P0501\] wn.secrets\[[01]\].secret')
[ "$nv" = 2 ] && [ "$ns" = 2 ] && held "B2c every missing reference is refused (2 mounts, R0304 and P0104; 2 secrets)" || bad "B2c $nv mount and $ns P0501 refusals: $OUT"

say "== B3: depth $DEPTH, $N routes naming missing gateways in one changeset"
df -h /System/Volumes/Data | tail -1 | awk '{print "  .. disk free: " $4}'
path=root/demo
for i in $(seq 1 $((DEPTH - 1))); do
	tenant "t$i" "$path" >/dev/null
	[ -n "$IDX" ] || { note "tenant $i under $path refused: $(say "$OUT" | head -2 | tr '\n' '|')"; break; }
	path=$path/t$i
done
note "deepest tenant: $path ($(say "$path" | tr -cd '/' | wc -c | tr -d ' ') below the root)"
cs "$path" "$(P workload page "$PAGE")"
committed || { bad "B3 setup: $OUT"; }
mk() { # mk PREFIX GATEWAY-PREFIX: N routes
	local l="" i
	for i in $(seq 1 "$N"); do l="$l${l:+,}$(P route "$1$i" "$(RT "$1$i" "$2${3:-$i}")")"; done
	printf '{"changes": [%s]}\n' "$l" >"$W/$1.json"
}
mk b edge ""
sed -i '' 's/"gateway": "edge[0-9]*"/"gateway": "edge"/g' "$W/b.json"
mk q miss
t0=$(now); nx plan -f "$W/b.json" --tenant "$path"; t1=$(now)
note "baseline: plan of $N routes naming edge: exit $CODE in $((t1 - t0)) ms: $(say "$OUT" | grep '^error' | head -2 | tr '\n' '|')"
t0=$(now); nx plan -f "$W/q.json" --tenant "$path"; t1=$(now)
nref=$(say "$OUT" | grep -c 'error\[R0206\]')
other=$(say "$OUT" | grep '^error' | grep -v R0206 | head -2 | tr '\n' '|')
nh=$(say "$OUT" | grep -c 'hints are given for the first 8')
[ "$nref" = "$N" ] && [ -z "$other" ] && held "B3a plan: $nref R0206 lines, $nh cap line, in $((t1 - t0)) ms" || bad "B3a plan: $nref R0206, exit $CODE, $((t1 - t0)) ms: $other"
# The apply, with a one-volume apply in another tenant during it.
(
	t0=$(now)
	o=$(NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" apply -f "$W/q.json" --tenant "$path" --dir "$D" 2>&1)
	t1=$(now)
	printf '%s\n%s\n' "$((t1 - t0))" "$o" >"$W/q.apply"
) &
QP=$!
sleep 0.05
printf '{"changes": [%s]}\n' "$(P volume side "$V")" >"$W/side.json"
t0=$(now); nx apply -f "$W/side.json" --tenant root/demo; t1=$(now)
SIDE="exit $CODE in $((t1 - t0)) ms"
wait "$QP"
qms=$(head -1 "$W/q.apply")
qref=$(grep -c 'error\[R0206\]' "$W/q.apply")
qother=$(grep '^error' "$W/q.apply" | grep -v R0206 | head -2 | tr '\n' '|')
[ "$qref" = "$N" ] && [ -z "$qother" ] && held "B3b apply: refused with $qref R0206 lines in $qms ms; a one-volume apply in root/demo meanwhile: $SIDE" ||
	bad "B3b apply: $qref R0206 in $qms ms: $qother; side apply $SIDE"
stop
summary
