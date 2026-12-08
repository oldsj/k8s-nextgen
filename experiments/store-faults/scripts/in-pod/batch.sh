#!/usr/bin/env bash
# In the pod: run several runs, JOBS at a time (each in its own slot), then
# mark the batch done. Started detached by scripts/run.sh.
#   batch.sh NAME ID...
NAME=$1; shift
JOBS=${JOBS:-1}
DONE=/work/results/.batch-$NAME
rm -f "$DONE.done"; : > "$DONE.log"
for s in $(seq 0 $((JOBS - 1))); do
	(
		i=0
		for id in "$@"; do
			if [ $((i % JOBS)) = "$s" ]; then
				echo "$(date -u +%T) start $id slot $s" >> "$DONE.log"
				SLOT=$((s + ${SLOT_BASE:-0})) bash /work/scripts/sfrun.sh "$id"
				echo "$(date -u +%T) end $id rc=$?" >> "$DONE.log"
			fi
			i=$((i + 1))
		done
	) &
done
wait
date -u +%T > "$DONE.done"
