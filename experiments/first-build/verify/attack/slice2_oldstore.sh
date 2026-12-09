#!/bin/sh
# Stage 3 slice 2 verifier, attack 8: a store made by the binary before slice 2 (OLD), opened
# by this slice's binary (NEW). As-of reads before the reference history existed must say the
# references are not known, and never guess.
# Usage: slice2_oldstore.sh OLD NEW WORK
OLD=$1 NEW=$2 WORK=$3
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
X3=$ROOT/examples/stage3
D=$WORK/o TOK=$WORK/otokens
mkdir -p "$D"
start() {
	rm -f "$D/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$1" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >>"$D.out" 2>>"$D.err" &
	echo $! >"$WORK/opid"
	i=0; while [ ! -f "$D/nextgen.addr" ]; do i=$((i+1)); [ $i -gt 300 ] && { echo "not ready: $(tail -3 "$D.err")"; exit 1; }; sleep 0.1; done
}
stop() { kill -TERM "$(cat "$WORK/opid")"; while kill -0 "$(cat "$WORK/opid")" 2>/dev/null; do sleep 0.1; done; }
OWN=$("$OLD" token add --file "$TOK" --person owner --role admin | tail -1)
nx() { NEXTGEN_TOKEN=$OWN "$@" --dir "$D" 2>&1; }
at() { nx "$1" apply -f "$2" --tenant "$3" | sed -n 's/^committed at index //p'; }
start "$OLD"
sed "s/NAME/demo/" "$X3/tenant.json" >"$WORK/odemo.json"; nx "$OLD" apply -f "$WORK/odemo.json" --tenant root >/dev/null
for k in team ticket; do nx "$OLD" apply -f "$X3/kind-$k.json" --tenant demo >/dev/null; done
I0=$(at "$OLD" "$X3/i0.json" demo)
I1=$(at "$OLD" "$X3/i1.json" demo)
stop
echo "old store: I0 $I0, I1 $I1"
start "$NEW"
printf '{"changes":[{"op":"put","kind":"team","name":"t7","fields":{}}]}\n' >"$WORK/o7.json"
I4=$(at "$NEW" "$WORK/o7.json" demo)
echo "first entry by the new binary: $I4"
for p in "$I0" "$I1" "$(echo "$I4" | awk -F. '{print $1"."$2-1}')" "$I4"; do
	echo "-- get ticket b --at $p"; nx "$NEW" get ticket b --tenant demo --at "$p" | grep -Ei 'as of|team|refer|not known|error'
	echo "-- get ticket b --at $p --field team.resolved"; nx "$NEW" get ticket b --tenant demo --at "$p" --field team.resolved
done
echo "-- history --id b (new binary)"; nx "$NEW" history --id "$(nx "$NEW" get ticket b --tenant demo --field id)" | grep -Ei 'rev|team|not known' | head -12
echo "-- diff --tenant demo across the boundary"; nx "$NEW" diff --tenant demo --from "$I0" --to "$I4"
stop
