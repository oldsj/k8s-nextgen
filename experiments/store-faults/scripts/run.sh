#!/usr/bin/env bash
# scripts/run.sh s1 [1a..1f] | s2 [2a..2c] | s3 [3a..3f] | s4 [4a|4b] | s5 [5a|5b] | s6 [6a..6e] | all
# Runs a scenario's runs in the pods, one detached in-pod batch per group,
# polling every 30 s, then copies the results into results/<scenario>/<run>/.
# FIRSTBUILD_REV picks the first-build commit (6e always uses 8465cd4).
# Runs that need the benchmark lock take it per run (each run is under 25 minutes).
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
source "$HERE/../../local.env"
kc() { kubectl --context "$SPIKE_KCTX" -n "$SPIKE_NS" "$@"; }
REPO=$(cd "$ROOT/../.." && pwd)
REV=$(git -C "$REPO" rev-parse --short "${FIRSTBUILD_REV:-750cd6d}")
FLOOR=${FLOOR:-$(cat "$ROOT/results/calibration/floor_ms" 2>/dev/null || echo 0.25)}
BYTEFLOOR=${BYTEFLOOR:-$(cat "$ROOT/results/calibration/bytefloor_ms" 2>/dev/null || echo 0)}

sync_scripts() {
	for p in sf-0 sf-1; do
		COPYFILE_DISABLE=1 tar --no-xattrs -C "$ROOT" -czf - dist -C "$ROOT/scripts/in-pod" . |
			kc exec -i "$p" -- bash -c 'mkdir -p /work/scripts /work/dist && cd /work && tar -xzf - && mv -f /work/*.sh /work/scripts/ 2>/dev/null; true'
	done
}

# launch POD "ENV" NAME ID...: start batch.sh detached in the pod; returns at once.
launch() {
	local pod=$1 env=$2; shift 2
	kc exec "$pod" -- bash -c "rm -f /work/results/.batch-$1.done; env $env setsid nohup bash /work/scripts/batch.sh $* >/dev/null 2>&1 < /dev/null &"
	sleep 10
}

# batch POD NAME JOBS PIN REV ID...: run detached in the pod, wait, fetch.
batch() {
	local pod=$1 name=$2 jobs=$3 pin=$4 rev=$5; shift 5
	launch "$pod" "SLOT_BASE=${SLOT_BASE:-0} DBCHECK=${DBCHECK:-} REV=$rev JOBS=$jobs PIN=$pin FLOOR=$FLOOR BYTEFLOOR=$BYTEFLOOR BW=${BW:-100}" "$name" "$@"
	until kc exec "$pod" -- test -f "/work/results/.batch-$name.done" 2>/dev/null; do sleep 30; done
	fetch "$pod" "$rev" "$@"
}

suffix() { # REV: the result directory's suffix, as sfrun.sh makes it
	local sfx=""
	case $1 in 750cd6d|8465cd4) ;; *) sfx="@$1" ;; esac
	[ -n "${DBCHECK:-}" ] && sfx="${sfx:-@$1}-$DBCHECK"
	echo "$sfx"
}

fetch() { # POD REV ID...
	local pod=$1 rev=$2; shift 2
	local paths=() sfx
	sfx=$(suffix "$rev")
	for id in "$@"; do paths+=("s${id:0:1}/$id$sfx"); done
	kc exec "$pod" -- tar -C /work/results -czf - "${paths[@]}" | tar -xzf - -C "$ROOT/results"
	# keep the repository small: anything over 800 KB goes outside it
	find "$ROOT/results" -type f -size +800k | while read -r f; do
		mkdir -p "$HOME/.cache/store-faults-big/$(dirname "${f#$ROOT/results/}")"
		mv "$f" "$HOME/.cache/store-faults-big/${f#$ROOT/results/}"
		echo "moved out of the repository (over 800 KB): ${f#$ROOT/}" >> "$ROOT/results/MOVED.txt"
	done
}

locked() { # POD NAME REV ID...: one run at a time under the lock
	local pod=$1 name=$2 rev=$3; shift 3
	for id in "$@"; do
		"$HERE/lock.sh" acquire
		batch "$pod" "$name-$id" 1 1 "$rev" "$id" || true
		"$HERE/lock.sh" release
	done
}

ids() { # expand a scenario/sub-run into run IDs
	case $1 in
	1a|1b) echo "$1-homelab $1-1k" ;;
	1c) echo "1c-1k" ;;
	1d|1e|1f) echo "$1-homelab" ;;
	2a|2b|2c|2a5|4a5) echo "$1-homelab" ;;
	3a) for p in log-synced apply-before apply-mid apply-after checkpoint-mid snapshot-copied snapshot-published; do echo "3a-$p-eager 3a-$p-strict"; done ;;
	3b) for i in $(seq -w 1 17); do echo "3b-$i"; done ;;   # 16 x 3 cuts + 1 x 3 = 51 cuts
	3c) for i in $(seq -w 1 7); do echo "3c-$i"; done ;;    # 7 x 3 = 21 torn cuts
	3d) for i in 1 2 3 4 5; do echo "3d-1k-$i"; done ;;     # 5 x 2 = 10 cuts
	3e) echo "3e-homelab" ;;
	3f) echo "3f-homelab" ;;
	4a) echo "4a-homelab" ;;
	4b) echo "4b-homelab 4b-1k" ;;
	5a) for w in 1 5 35; do for k in 1 2 3; do echo "5a-$w-$k"; done; done ;;
	5b) for w in 1 5 35; do for k in $(seq -w 1 10); do echo "5b-$w-$k"; done; done ;;
	6a) for k in 1 2 3; do echo "6a-homelab-$k 6a-1k-$k"; done ;;
	6b) for b in 25 50 100 200; do echo "6b-$b-baseline 6b-$b-double"; done; echo "6b-25-baseline-1k 6b-50-baseline-1k" ;;
	6c) echo "6c-phases 6c-qd32" ;;
	6d) echo "6d-homelab" ;;
	6e) echo "6e-homelab 6e-1k" ;;
	esac
}

run_sub() { # SUB
	local sub=$1 list
	list=$(ids "$sub")
	case $sub in
	3a|3b|3c|5a|5b) batch sf-1 "$sub-$REV" 2 0 "$REV" $list ;;
	3d) batch sf-1 "$sub-$REV" 1 0 "$REV" $list ;;
	3e) # the outage needs no lock; the restart window does, so the lock is held for the whole run only if LOCK3E=1
		batch sf-0 "$sub-$REV" 1 1 "$REV" $list ;;
	6e) locked sf-0 "$sub" 8465cd4 $list ;;
	6b) for id in $list; do BWID=$(echo "$id" | cut -d- -f2); "$HERE/lock.sh" acquire; batch_bw "$id" "$BWID"; "$HERE/lock.sh" release; done ;;
	*) locked sf-0 "$sub" "$REV" $list ;;
	esac
}

batch_bw() { # 6b: B per run
	local id=$1 bw=$2
	launch sf-0 "DBCHECK=${DBCHECK:-} REV=$REV JOBS=1 PIN=1 FLOOR=$FLOOR BYTEFLOOR=$BYTEFLOOR BW=$bw" "6b-$id" "$id"
	until kc exec sf-0 -- test -f "/work/results/.batch-6b-$id.done" 2>/dev/null; do sleep 30; done
	fetch sf-0 "$REV" "$id"
}

sync_scripts
case ${1:-} in
s1|s2|s3|s4|s5|s6)
	n=${1#s}
	if [ $# -gt 1 ]; then subs=("${@:2}"); else
		case $n in 1) subs=(1a 1b 1c 1d 1e 1f) ;; 2) subs=(2a) ;; 3) subs=(3a 3b 3c 3d 3f) ;; 4) subs=(4a 4b) ;; 5) subs=(5a 5b) ;; 6) subs=(6a 6b 6c 6d 6e) ;; esac
	fi
	for s in "${subs[@]}"; do run_sub "$s"; done ;;
one) shift; POD=${POD:-sf-1}; batch "$POD" "one-$1" "${JOBS:-1}" 0 "$REV" "$@" ;;
all)
	"$HERE/calibrate.sh"
	for s in s3 s5 s1 s6 s2 s4; do "$0" "$s"; done ;;
*) echo "usage: $0 s1..s6 [sub...] | one ID... | all" >&2; exit 2 ;;
esac
