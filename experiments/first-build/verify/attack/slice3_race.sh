#!/bin/bash
# Slice 3 attack 2: writes, a delete and a put of a new ticket race the convert of ticket.size,
# on a copy of the base store (slice3_common.sh: base). Admission is one turn at a time, so
# each write lands wholly before or wholly after the migration; none may leave a failed entry
# or an object outside the kind's current revision. Usage: NEXTGEN=... W=... bash slice3_race.sh
. "$(dirname "$0")/slice3_common.sh"
copy "$W/base" "$W/race"
start "$W/race" || exit 1
for round in 1 2 3; do
	pids=""
	i=0
	while [ $i -lt 2 ]; do
		printf '{"changes": [{"op": "put", "kind": "ticket", "name": "t%d", "fields": {"size": "%d", "team": "t1"}}]}\n' $i $((round * 10)) >"$W/rw$i.json"
		(nx apply -f "$W/rw$i.json" --tenant demo; say "w$i $CODE $(say "$OUT" | head -1)") >"$W/rw$i.out" &
		pids="$pids $!"
		i=$((i + 1))
	done
	printf '{"changes": [{"op": "put", "kind": "ticket", "name": "s%d", "fields": {"size": "%d", "team": "t1"}}]}\n' $round $round >"$W/rs.json"
	(as3 apply -f "$W/rs.json" --tenant demo/sub; say "p3 $CODE $(say "$OUT" | head -1)") >"$W/rs.out" &
	pids="$pids $!"
	printf '{"changes": [{"op": "delete", "kind": "ticket", "name": "t2%d"}]}\n' $round >"$W/rd.json"
	(nx apply -f "$W/rd.json" --tenant demo; say "del $CODE $(say "$OUT" | head -1)") >"$W/rd.out" &
	pids="$pids $!"
	printf '{"changes": [{"op": "put", "kind": "ticket", "name": "new%d", "fields": {"size": "1", "team": "t1"}}]}\n' $round >"$W/rn.json"
	(as3 apply -f "$W/rn.json" --tenant demo/sub; say "new $CODE $(say "$OUT" | head -1)") >"$W/rn.out" &
	pids="$pids $!"
	case $round in
	1) kf=$W/k5.json ;;
	2) sed 's/"base": "int"}/"base": "string", "max_len": 16}/; s/"fallback": 0/"fallback": "0"/' "$W/k5.json" >"$W/k6.json"; kf=$W/k6.json ;;
	3) sed 's/"base": "string", "max_len": 16}/"base": "int"}/; s/"fallback": "0"/"fallback": 0/' "$W/k6.json" >"$W/k7.json"; kf=$W/k7.json ;;
	esac
	nx apply -f "$kf" --tenant demo
	mig="$CODE $(say "$OUT" | grep -E 'committed|rewritten|error|failed' | tr '\n' ';')"
	wait $pids
	note "round $round: migration: $mig"
	note "round $round: $(cat "$W"/rw*.out "$W/rs.out" "$W/rd.out" "$W/rn.out" | awk '{print $1":"$2}' | tr '\n' ' ')"
	cat "$W"/rw*.out "$W/rs.out" "$W/rd.out" "$W/rn.out" | grep -v ' 0 ' | grep -v ' 2 error' | head -3
	note "round $round: failed_entries $(field failed_entries); kind revision $(krev); $(counts | tr '\n' ';' | sed 's/ (tables[^;]*//g; s/ (extends[^;]*//g')"
done
stop
