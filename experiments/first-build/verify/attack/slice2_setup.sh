#!/bin/sh
# Stage 3 slice 2 verifier: stand up the step 2 scenario of scripts/stage3.sh in WORK
# (plus a sibling tenant demo/sib with ticket sibt) and leave the server running.
# Prints shell assignments to stdout; source them.
# Usage: slice2_setup.sh BIN WORK
set -eu
BIN=$1 WORK=$2
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
X3=$ROOT/examples/stage3
TOK=$WORK/tokens D=$WORK/h
mkdir -p "$WORK"
export NEXTGEN_READ_CHECK=$WORK/nested-reads
start() {
	rm -f "$D/nextgen.addr"; mkdir -p "$D"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >>"$D.out" 2>>"$D.err" &
	echo $! >"$WORK/pid"
	i=0; while [ ! -f "$D/nextgen.addr" ]; do i=$((i+1)); [ $i -gt 300 ] && { echo "not ready" >&2; exit 1; }; sleep 0.1; done
}
stop() { kill -TERM "$(cat "$WORK/pid")"; while kill -0 "$(cat "$WORK/pid")" 2>/dev/null; do sleep 0.1; done; }
OWN=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
nx() { NEXTGEN_TOKEN=$OWN "$BIN" "$@" --dir "$D"; }
at() { nx apply -f "$1" --tenant "$2" | sed -n 's/^committed at index //p'; }
start
sed "s/NAME/demo/" "$X3/tenant.json" >"$WORK/demo.json"; nx apply -f "$WORK/demo.json" --tenant root >/dev/null
sed "s/NAME/sub/" "$X3/tenant.json" >"$WORK/sub.json"; nx apply -f "$WORK/sub.json" --tenant demo >/dev/null
sed "s/NAME/sib/" "$X3/tenant.json" >"$WORK/sib.json"; nx apply -f "$WORK/sib.json" --tenant demo >/dev/null
for k in team ticket roster; do nx apply -f "$X3/kind-$k.json" --tenant demo >/dev/null; done
sed "s/SIZE/1/" "$X3/sub-ticket.json" >"$WORK/s1.json"; nx apply -f "$WORK/s1.json" --tenant demo/sub >/dev/null
sed "s/SIZE/9/;s/\"s\"/\"sibt\"/" "$X3/sub-ticket.json" >"$WORK/sib1.json"; nx apply -f "$WORK/sib1.json" --tenant demo/sib >/dev/null
P2=$("$BIN" token add --file "$TOK" --person p2 --role admin --tenant root/demo/sub | tail -1)
stop; start
I0=$(at "$X3/i0.json" demo); X=$(nx get team t1 --tenant demo --field id)
I1=$(at "$X3/i1.json" demo)
sed "s/SIZE/2/" "$X3/sub-ticket.json" >"$WORK/s2.json"; at "$WORK/s2.json" demo/sub >/dev/null
I2=$(at "$X3/i2.json" demo)
I3=$(at "$X3/i3.json" demo)
Y=$(nx get team t1 --tenant demo --field id); T2=$(nx get team t2 --tenant demo --field id)
TA=$(nx get ticket a --tenant demo --field id); TB=$(nx get ticket b --tenant demo --field id)
TS=$(nx get ticket s --tenant demo/sub --field id); TSIB=$(nx get ticket sibt --tenant demo/sib --field id)
cat <<V
BIN=$BIN; WORK=$WORK; D=$D; TOK=$TOK; OWN=$OWN; P2=$P2
I0=$I0; I1=$I1; I2=$I2; I3=$I3; X=$X; Y=$Y; T2=$T2; TA=$TA; TB=$TB; TS=$TS; TSIB=$TSIB
V
