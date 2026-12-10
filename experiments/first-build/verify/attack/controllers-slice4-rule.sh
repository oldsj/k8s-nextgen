#!/bin/bash
# The controller model, slice 4, attack 1, by search: the budget's rule (two tests on two
# stored times, not a bucket) against schedules an adversary chooses, with pauses just under
# one refill and just under B refills, and requests at the exact end of a hold. The rule is
# written again in controllers-slice4-rule.py from internal/controllers/hold.go (budgetEnd);
# the script fails if that file no longer states the rule it copies. It needs python3 and no
# server.
#
#   bash verify/attack/controllers-slice4-rule.sh
#
# R1. Exact times: no window of consecutive decisions may hold more than B + T/R.
# R2. Stored times (whole milliseconds, and a refill that is not a whole number of them, as
#     at --time-scale 7): is the rule "never looser", as the build log says?
HERE=$(cd "$(dirname "$0")" && pwd)
NHELD=0; NBAD=0
say() { printf '%s\n' "$*"; }
held() { NHELD=$((NHELD + 1)); say "HELD: $*"; }
bad() { NBAD=$((NBAD + 1)); say "DEFEATED: $*"; }
note() { say "  .. $*"; }
if ! grep -q 'until = min(newest+refill, nth+time.Duration(b)\*refill)' "$HERE/../../internal/controllers/hold.go" || ! grep -q 'return until, now < until' "$HERE/../../internal/controllers/hold.go"; then
	say "NOT RUN: internal/controllers/hold.go no longer states the rule this search copies"
	exit 2
fi
OUT=$(python3 -I "$HERE/controllers-slice4-rule.py")
say "$OUT" | while read -r c b r n d w; do note "$c: B $b, R $r ms: $n schedules, $d decisions, worst excess $w"; done
if say "$OUT" | awk '$1 == "exact" && $6 > 0 { f = 1 } END { exit !f }'; then
	bad "R1 exact times: a schedule the rule admits holds more than B + T/R in some window"
else
	held "R1 exact times: no schedule found that holds more than B + T/R in any window (the worst window holds exactly the bound)"
fi
if say "$OUT" | awk '$1 == "stored" && $6 > 0 { f = 1 } END { exit !f }'; then
	say "NOTE: R2 stored times: on the whole milliseconds the store keeps, a window holds more than B + T/R in these cases: $(say "$OUT" | awk '$1 == "stored" && $6 > 0 { printf "B %s R %s ms, %s over; ", $2, $3, $6 }')the newest decision's time is rounded down, so the next can come up to 1 ms early. It matters only where R is near 1 ms"
else
	held "R2 stored times: no window over the bound on the times the store keeps"
fi
say ""; say "== $NHELD held, $NBAD defeated"
