#!/bin/bash
# Typed references, slice 2: the refusal's hints (plans/typed-references.md, decision 7;
# "What an independent verifier should attack", items 5 and 6). Each case prints HELD or
# DEFEATED.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/typed-refs-slice2-hints.sh
#   DEPTHS="1 8 32 64" MISSING="1 10 40" ...
#
# H. What a hint names: several kinds holding the name; a retiring object; a sibling tenant;
#    the nearest tenant above when two above hold it; a token scoped below the root.
# K. What a hint costs: in a tenant DEPTH deep, a workload naming MISSING secrets that do not
#    exist: plan is refused with the hints, inside the read budget (no error), and its time
#    and the server's errors are shown. The same plan with secrets that exist is the baseline.
. "$(dirname "$0")/typed-refs-slice2-common.sh"
DEPTHS=${DEPTHS:-"1 8 64"}
MISSING=${MISSING:-"1 10 40"}

start "$W/h" || exit 2
tenant a >/dev/null
tenant b root/a >/dev/null
tenant sib >/dev/null
secretset x root rx
secretset x root/a ax
secretset sibsec root/sib s
cs root/a/b "$(P volume dual "$V")" "$(P workload dual "$(wl "[]" "[]")")"
committed || { say "setup refused: $OUT"; exit 2; }
cs root/a/b "$(P volume gone "$V")"
cs root/a/b "$(Dl volume gone)"

say "== H: what a hint names"
csplan root/a/b "$(P workload w1 "$(wl "[]" "[$(s dual /run/secrets/d)]")")"
has '  dual is a volume, not a secret' && has '  dual is a workload, not a secret' && held "H1 a name held by a volume and a workload gives both lines" || bad "H1: $OUT"
csplan root/a/b "$(P workload w2 "$(wl "[]" "[$(s gone /run/secrets/g)]")")"
has 'gone is a volume' && bad "H2 a retiring volume is hinted: $OUT" || held "H2 a retiring volume is not hinted"
csplan root/a/b "$(P workload w3 "$(wl "[]" "[$(s sibsec /run/secrets/s)]")")"
has 'sibsec is in' && bad "H3 a sibling's secret is hinted: $OUT" || held "H3 a secret in a sibling tenant (root/sib) is not hinted"
csplan root/a/b "$(P workload w4 "$(wl "[]" "[$(s x /run/secrets/x)]")")"
n=$(say "$OUT" | grep -c 'is in root')
has '  secret x is in root/a;' && [ "$n" = 1 ] && held "H4 x in root and root/a: one line, the nearest, root/a" || bad "H4: $OUT"
csplan root/a/b "$(P workload w5 "$(wl "[$(m x /x)]" "[]")")"
has 'x is a secret, not a volume' && bad "H5 a volume reference hints a secret in the same tenant? $OUT" || note "H5 a volume reference naming x (a secret above, none here): $(say "$OUT" | grep -A2 R0304 | tr '\n' '|')"
LOW=$("$NEXTGEN" token add --file "$TOK" --person low --role admin --tenant root/a/b | tail -1)
asT "$LOW" plan -f "$W/$(ls -t "$W" | grep '^cs\.' | head -1)" --tenant root/a/b
has 'is in root' && bad "H6 a token scoped to root/a/b is shown a hint naming root: $OUT" || held "H6 a token scoped to root/a/b cannot plan: $(say "$OUT" | grep -o 'error\[[A-Z0-9]*\]' | head -1)"
# A token scoped below the root reads get/list/history/diff only: none of them prints a hint.
cs root/a/b "$(P workload w6 "$(wl "[]" "[]")")"
asT "$LOW" get workload w6 --tenant root/a/b
has 'is in root' && bad "H7 get as the scoped token names root: $OUT" || held "H7 get as the scoped token: no hint text"
stop

say "== K: what hints cost in a deep tenant"
for depth in $DEPTHS; do
	DD=$W/k$depth
	start "$DD" || exit 2
	path=root
	for i in $(seq 1 "$depth"); do
		tenant "t$i" "$path" >/dev/null
		[ -n "$IDX" ] || { say "tenant $i under $path refused: $OUT"; break; }
		path=$path/t$i
	done
	for n in $MISSING; do
		list=""
		for i in $(seq 1 "$n"); do list="$list${list:+, }$(s "miss$i" "/run/secrets/m$i")"; done
		t0=$(python3 -I -c 'import time; print(time.time())')
		csplan "$path" "$(P workload k "$(wl "[]" "[$list]")")"
		t1=$(python3 -I -c 'import time; print(time.time())')
		ms=$(python3 -I -c "print(int(($t1-$t0)*1000))")
		nref=$(say "$OUT" | grep -c 'error\[P0501\]')
		if [ "$nref" = "$n" ]; then
			held "K depth $depth, $n missing secrets: refused P0501 x$nref in $ms ms"
		else
			bad "K depth $depth, $n missing secrets: $nref P0501 refusals, exit $CODE, $ms ms: $(say "$OUT" | grep -v '^ ' | grep -v P0501 | head -3 | tr '\n' '|')"
		fi
	done
	# The baseline: the same plan with secrets that exist, no hints.
	n=${MISSING##* }
	for i in $(seq 1 "$n"); do secretset "have$i" "$path" v; done
	list=""
	for i in $(seq 1 "$n"); do list="$list${list:+, }$(s "have$i" "/run/secrets/h$i")"; done
	t0=$(python3 -I -c 'import time; print(time.time())')
	csplan "$path" "$(P workload k "$(wl "[]" "[$list]")")"
	t1=$(python3 -I -c 'import time; print(time.time())')
	note "baseline, depth $depth, $n secrets that exist: exit $CODE in $(python3 -I -c "print(int(($t1-$t0)*1000))") ms"
	stop
done
summary
