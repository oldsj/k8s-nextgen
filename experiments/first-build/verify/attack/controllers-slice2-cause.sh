#!/bin/bash
# The controller model, slice 2, attack 3: D0109 and replay. A decision comes only from a
# controller inside the server, and `nextgen debug decide` fails at its first step (an older
# fault, see the report), so nothing outside the binary can send a decision with a cause of
# its choice. This script therefore takes a second binary, built from this tree with
# verify/attack/controllers-slice2-cause.patch applied: its runtime, for a workload named
# web or stale, sends decisions whose cause is wrong, and logs what admission answered.
#
#   (cd a scratch copy of experiments/first-build && patch -p0 <verify/attack/controllers-slice2-cause.patch && go build -o /tmp/nextgen-cause ./cmd/nextgen)
#   NEXTGEN=/path/to/nextgen NEXTGEN_CAUSE=/path/to/nextgen-cause W=/empty/dir bash verify/attack/controllers-slice2-cause.sh
#
# U1. For web: a decision whose index read at is one below the change that invoked it.
#     Admission should refuse it (D0109): a controller cannot have decided on a change it had
#     not read.
# U2. For web: the same request ID sent again with another read_at, and again unchanged.
# U3. For stale: a decision with a declaration revision that is not current, one read at an
#     index the store has not reached, and one with no cause. Each should be D0109.
# U4. The same across a restart: the decisions stored keep their cause, and the unchanged
#     request still replays.
. "$(dirname "$0")/controllers-slice2-common.sh"
: "${NEXTGEN_CAUSE:?give NEXTGEN_CAUSE, a binary built with controllers-slice2-cause.patch}"
REAL=$NEXTGEN
NEXTGEN=$NEXTGEN_CAUSE
B=$W/u
up "$B" || exit 2
tenant demo >/dev/null
node "$B.f" ""
cs demo "$(P workload web "$(wl "[]" "[]")")"; IW=$IDX
cs demo "$(P workload stale "$(wl "[]" "[]")")"
waitconv web demo; waitconv stale demo
cs demo "$(P workload web "{$IMG, \"env\": {\"A\": \"1\"}}")"; IC=$IDX
waitview 20 2 view workload web --tenant demo --field instance.generation
sleep 1
nx decisions --from 1.0 --tenant demo --workload web --controller controller:instances --cause
say "$OUT" | grep 'cause:' | sed 's/^ */  .. web: /' | cut -c1-200
below=$(say "$OUT" | grep 'cause: a change at' | sed -n 's/.*a change at [0-9]*\.\([0-9]*\) .*; read at [0-9]*\.\([0-9]*\);.*/\1 \2/p' | awk '$2 < $1 {n++} END {print n + 0}')
if [ "$below" = 0 ]; then held "U1 no stored decision of controller:instances for web was read below the change that invoked it"; else bad "U1 admission accepted $below decisions whose index read at is below the change that invoked them: D0109 does not compare the two"; fi
grep -h 'MUT' "$B.out" "$B.err" | sed 's/^[0-9:. ]*//' | sort | uniq -c | cut -c1-330 | while read -r l; do note "$l"; done
m() { grep -h "MUT $1" "$B.out" "$B.err" | head -1; }
case $(m "the same request with another read_at") in *P0702*|*"other content"*) held "U2 the same request ID with another read_at is refused as other content" ;; *) bad "U2 the same request with another read_at: $(m "the same request with another read_at" | cut -c1-200)" ;; esac
case $(m "the same request again, unchanged") in *"err=<nil>"*) held "U2 the same request sent again unchanged is replayed: $(m "the same request again, unchanged" | sed 's/.*MUT //' | cut -c1-120)" ;; *) bad "U2 the unchanged request was not replayed: $(m "the same request again, unchanged" | cut -c1-200)" ;; esac
for what in "a decision with another declaration revision" "a decision read at a future index" "a decision with no cause"; do
	case $(m "$what") in *D0109*) held "U3 $what is refused D0109" ;; *) bad "U3 $what: $(m "$what" | cut -c1-200)" ;; esac
done
N0=$(nx decisions --from 1.0 --tenant demo --count; say "$OUT")
C0=$(nx decisions --from 1.0 --tenant demo --cause; say "$OUT" | grep -c 'cause:')
say "== U4: across a restart"
stopfake; kill9
NEXTGEN=$REAL
up "$B" || exit 2
N1=$(nx decisions --from 1.0 --tenant demo --count; say "$OUT")
C1=$(nx decisions --from 1.0 --tenant demo --cause; say "$OUT" | grep -c 'cause:')
[ "$N0" = "$N1" ] && [ "$C0" = "$C1" ] && held "U4 after kill -9 and a start with the unpatched binary, the same $N1 decisions with $C1 causes are stored" || bad "U4 decisions $N0 -> $N1, causes $C0 -> $C1 across the restart"
audit; ok "$CODE" "U4 the audit scan after the restart decides nothing" "$(say "$OUT" | grep C0102 | head -1)"
stop
summary
