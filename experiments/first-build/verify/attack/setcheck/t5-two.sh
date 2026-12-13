#!/usr/bin/env bash
# t5-two.sh N TIME1 TIME2 [STAGGER_MS_MAX]: claim F. N times: two fresh runs of `volume restore`
# of both volumes, to two different backup sets, started within milliseconds of each other
# (the second after a random stagger of 0 to STAGGER_MS_MAX ms, 30 by default). After each: the
# exits, which run declared, what each volume was made from, and whether each volume's counter
# file is, byte for byte, that of the backup it says it was made from, and both of one set.
. /var/tmp/sc/lib.sh
N=$1 T1=$2 T2=$3 MAXMS=${4:-30}
wstop
mkdir -p "$SC/ref" "$SC/two"
plan_ids() { # plan_ids TIME -> "IDA IDB"
	"$BIN" volume restore tasks-db tasks-files --tenant "$T" --from "$1" --plan 2>/dev/null </dev/null >"$SC/two/plan"
	echo "$(sed -n 's/^  volume tasks-db: backup \([0-9a-f]*\), taken.*/\1/p' "$SC/two/plan") $(sed -n 's/^  volume tasks-files: backup \([0-9a-f]*\), taken.*/\1/p' "$SC/two/plan")"
}
read -r A1 B1 <<<"$(plan_ids "$T1")"
read -r A2 B2 <<<"$(plan_ids "$T2")"
[ -n "$A1" ] && [ -n "$B1" ] && [ -n "$A2" ] && [ -n "$B2" ] && [ "$A1" != "$A2" ] || { echo "the two times do not name two sets: $A1 $B1 / $A2 $B2"; exit 2; }
echo "run 1 --from $T1: tasks-db ${A1:0:8}, tasks-files ${B1:0:8}; run 2 --from $T2: tasks-db ${A2:0:8}, tasks-files ${B2:0:8}"
for p in "tasks-db $A1" "tasks-files $B1" "tasks-db $A2" "tasks-files $B2"; do
	set -- $p
	[ -f "$SC/ref/$2" ] && continue
	rm -rf "$SC/fetch"; off fetch "$1" --id "$2" --to "$SC/fetch/x" >/dev/null 2>&1
	cp "$(find "$SC/fetch/x" -name sc-counter | head -1)" "$SC/ref/$2" || { echo "no counter in backup $2"; exit 2; }
done
rm -rf "$SC/fetch"
for i in $(seq 1 "$N"); do
	# room: the copies set aside by earlier restores are removed, as a person would
	for lv in $(lvs --noheadings -o lv_name nextgen | grep ngv-aside-); do lvremove -q -y "nextgen/$lv" >/dev/null 2>&1; done
	ms=$((RANDOM % (MAXMS + 1)))
	first=$((RANDOM % 2 + 1))
	if [ "$first" = 1 ]; then Fa=$T1 Fb=$T2 Oa=1 Ob=2; else Fa=$T2 Fb=$T1 Oa=2 Ob=1; fi
	c0=$("$BIN" status </dev/null | awk '$1 == "commit" { print $2 }')
	"$BIN" volume restore tasks-db tasks-files --tenant "$T" --from "$Fa" --timeout 100s >"$SC/two/$i-run$Oa" 2>&1 </dev/null &
	pa=$!
	sleep "0.$(printf '%03d' "$ms")"
	"$BIN" volume restore tasks-db tasks-files --tenant "$T" --from "$Fb" --timeout 100s >"$SC/two/$i-run$Ob" 2>&1 </dev/null &
	pb=$!
	wait "$pa"; ea=$?
	wait "$pb"; eb=$?
	if [ "$Oa" = 1 ]; then e1=$ea e2=$eb; else e1=$eb e2=$ea; fi
	d1=$(grep -c '^declared again at index [1-9]' "$SC/two/$i-run1") d2=$(grep -c '^declared again at index [1-9]' "$SC/two/$i-run2")
	x1=$(grep -c '^deleted at index [1-9]' "$SC/two/$i-run1") x2=$(grep -c '^deleted at index [1-9]' "$SC/two/$i-run2")
	waitready 150; wr=$?
	fa=$("$BIN" get volume tasks-db --tenant home --field from_backup 2>/dev/null </dev/null | unq)
	fb=$("$BIN" get volume tasks-files --tenant home --field from_backup 2>/dev/null </dev/null | unq)
	case "$fa $fb" in "$A1 $B1") set_=1 ;; "$A2 $B2") set_=2 ;; *) set_="MIXED-OR-OTHER" ;; esac
	da=BAD db=BAD
	[ -f "$SC/ref/$fa" ] && cmp -s "$SC/ref/$fa" "$(cpath tasks-db)" && da=same
	[ -f "$SC/ref/$fb" ] && cmp -s "$SC/ref/$fb" "$(cpath tasks-files)" && db=same
	aside=$(lvs --noheadings -o lv_name nextgen | grep -c ngv-aside-)
	echo "round $i: run $first first, the other $ms ms later; exits run1 $e1, run2 $e2; deletes $x1 and $x2; declares $d1 and $d2; ready $([ $wr = 0 ] && echo yes || echo NO: tasks $(vf tasks hold) tasks-db $(vf tasks-db hold)); volumes from set $set_ (tasks-db ${fa:0:8} data $da, tasks-files ${fb:0:8} data $db); copies set aside $aside; commits $c0 to $("$BIN" status </dev/null | awk '$1 == "commit" { print $2 }')"
	for r in 1 2; do grep -hE 'refused|error\[|nothing was written|another run|already|wait ended|nothing is lost' "$SC/two/$i-run$r" | cut -c1-230 | sed "s/^/     run$r | /"; done
	[ $wr = 0 ] || { echo "stopping: the workloads are not ready"; exit 1; }
done
