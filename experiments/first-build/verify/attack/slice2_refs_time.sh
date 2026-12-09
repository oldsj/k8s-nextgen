#!/bin/sh
# Stage 3 slice 2 verifier, attacks 3, 4 and 6: past references, reads by time, and as-of
# when one name maps to several objects. Source slice2_setup.sh's output (ENV as $1).
. "$1"
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
nx() { NEXTGEN_TOKEN=$OWN "$BIN" "$@" --dir "$D" 2>&1; echo "  [exit $?]"; }
ap() { printf '%s\n' "$2" >"$WORK/ap.json"; NEXTGEN_TOKEN=$OWN "$BIN" apply -f "$WORK/ap.json" --tenant "$1" --dir "$D" 2>&1 | sed -n 's/^committed at index //p'; }
dec() { echo "${1%.*}.$((${1#*.} - 1))"; }
inc() { echo "${1%.*}.$((${1#*.} + 1))"; }

echo "== 3a. a ticket points at t1 between X's delete and Y's create? (I2 < J < I3 is not possible: write c now, at t9 unresolved)"
J1=$(ap demo '{"changes":[{"op":"put","kind":"ticket","name":"c","fields":{"size":"1","team":"t9"}}]}')
J2=$(ap demo '{"changes":[{"op":"put","kind":"team","name":"t9","fields":{"lead":"z"}}]}')
echo "c written at $J1 (t9 unresolved), t9 written at $J2"
for p in $(dec $J1) $J1 $(dec $J2) $J2 $(inc $J2); do echo "-- get ticket c --at $p"; nx get ticket c --tenant demo --at $p | grep -E 'as of|team|error'; done

echo "== 3b. one entry: the ticket before its team, and a ticket that changes team twice is refused?"
J3=$(ap demo '{"changes":[{"op":"put","kind":"ticket","name":"d","fields":{"size":"1","team":"t10"}},{"op":"put","kind":"team","name":"t10","fields":{}}]}')
echo "d and t10 at $J3"; nx get ticket d --tenant demo --at $J3 | grep -E 'as of|team|error'
printf '%s\n' '{"changes":[{"op":"put","kind":"ticket","name":"d","fields":{"size":"1","team":"t9"}},{"op":"put","kind":"ticket","name":"d","fields":{"size":"2","team":"t10"}}]}' >"$WORK/ap2.json"
NEXTGEN_TOKEN=$OWN "$BIN" apply -f "$WORK/ap2.json" --tenant demo --dir "$D" 2>&1 | head -3

echo "== 3c. get --at exactly at, one before and one after b's change at I1=$I1"
for p in $(dec $I1) $I1 $(inc $I1); do echo "-- $p"; nx get ticket b --tenant demo --at $p --field team.resolved; done

echo "== 6. name reuse: team t1 at I1, I2, I3; list team at I2 and I3"
for p in $I1 $I2 $I3; do echo "-- get team t1 --at $p"; nx get team t1 --tenant demo --at $p | grep -E 'as of|^id|state|lead|error' ; done
for p in $I2 $I3; do echo "-- list team --at $p"; nx list team --tenant demo --at $p; done
echo "-- list team now"; nx list team --tenant demo | head -8

echo "== 4. reads by time"
T0=$(NEXTGEN_TOKEN=$OWN "$BIN" get ticket a --tenant demo --at $I0 --dir "$D" | sed -n 's/^as of index [^,]*, commit time //p')
T1=$(NEXTGEN_TOKEN=$OWN "$BIN" get ticket a --tenant demo --at $I1 --dir "$D" | sed -n 's/^as of index [^,]*, commit time //p')
echo "T0=$T0 (I0 $I0)  T1=$T1 (I1 $I1)"
base=${T0%Z}
for t in "$T0" "${base}000001Z" "${base}000000Z" "$(python3 -I -c "
import datetime,sys
t=datetime.datetime.fromisoformat('$T0'.replace('Z','+00:00'))-datetime.timedelta(microseconds=1)
print(t.strftime('%Y-%m-%dT%H:%M:%S.%f')+'999Z')")" \
	"$(echo "$T0" | sed 's/Z$/+00:00/')" "$(python3 -I -c "
import datetime
t=datetime.datetime.fromisoformat('$T0'.replace('Z','+00:00')).astimezone(datetime.timezone(datetime.timedelta(hours=-5)))
print(t.isoformat(timespec='milliseconds'))")" \
	"$(echo "$T0" | tr 'TZ' 'tz')" "$(echo "$T0" | sed 's/T/ /')" "${T0%.*}Z" \
	1970-01-01T00:00:00Z 0001-01-01T00:00:00Z 2999-01-01T00:00:00Z 9999-12-31T23:59:59Z \
	2026-13-01T00:00:00Z "12:00" "T" "-1" "0" "1.0" "0.$(echo $I1 | cut -d. -f2)" "2.1" "1.99999999999999999999" "+5" " 1.15" "1.15 "; do
	printf -- '-- at [%s]: ' "$t"
	NEXTGEN_TOKEN=$OWN "$BIN" get ticket a --tenant demo --at "$t" --dir "$D" 2>&1 | grep -E 'as of|size|error' | tr '\n' ' '; echo
done
echo "-- list ticket --at 0.$(echo $I1 | cut -d. -f2) (a generation that never was)"
nx list ticket --tenant demo --at "0.$(echo $I1 | cut -d. -f2)"
echo "-- same commit time: how many store_log rows share T0's ms?"
