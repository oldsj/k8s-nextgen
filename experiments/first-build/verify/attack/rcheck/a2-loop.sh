#!/usr/bin/env bash
# a2-loop.sh MODE TRIES [BASE STEP]: run a2.sh in MODE until one run shows a break, at most TRIES times.
# Each run's output is kept as WORKDIR/a2-MODE-try-N.out; the last run's work directory is
# WORKDIR/run-a2-MODE. NEXTGEN names the binary and WORKDIR the folder (lib.sh).
S=$(cd "$(dirname "$0")" && pwd)
MODE=$1 TRIES=$2 BASE=${3:-2.95} STEP=${4:-0.03}
: "${NEXTGEN:?set NEXTGEN to the binary under test}" "${WORKDIR:?set WORKDIR to a folder outside the tree for the runs}"
mkdir -p "$WORKDIR"
# TAG names the outputs apart, as a2-MODE-TAGtry-N.out.
TAG=${TAG:-}
n=1
while [ $n -le "$TRIES" ]; do
	o=$WORKDIR/a2-$MODE-${TAG}try-$n.out
	bash "$S/a2.sh" "$BASE" "$STEP" "$MODE" >"$o" 2>&1
	grep '^a2 \|^STOP' "$o" | sed "s/^/try $n: /"
	grep -c 'decision refused' "$WORKDIR/run-a2-$MODE/main.out" | sed "s/^/try $n: decisions refused on the server's log: /"
	grep -q '^BROKEN' "$o" && { echo "break shown in try $n"; exit 0; }
	n=$((n + 1))
done
echo "no break in $TRIES tries"
