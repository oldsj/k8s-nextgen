#!/usr/bin/env bash
# Reruns the independent verifier's attacks on stage 1 (verify/REPORT.md) in the dev pod.
#
#   experiments/first-build/verify/run.sh fairsim fail writers     # some attacks
#   experiments/first-build/verify/run.sh all                      # every attack
#   COMMIT=a93f0b6 experiments/first-build/verify/run.sh all       # the code at a commit (default a93f0b6)
#   STAGE1=3 experiments/first-build/verify/run.sh                 # scripts/stage1.sh three times
#
# It exports the commit with git archive into a temporary directory outside the repository,
# adds this folder (verify/) to it, cross-compiles nextgen and the attack driver for
# linux/amd64 with nice -n 19 go build -p 2, copies them into the pod with one kubectl exec,
# and runs everything there with a second. Context, namespace and pod come from
# experiments/local.env (SPIKE_KCTX, SPIKE_NS) and POD (default first-build-dev).
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../../.." && pwd)
COMMIT=${COMMIT:-a93f0b6}
POD=${POD:-first-build-dev}
DEST=${DEST:-/work/stage1-verify}
STAGE1=${STAGE1:-0}
ATTACKS="$*"
[ "$ATTACKS" = all ] && ATTACKS="fairsim fairsim2 fixes reqid writers kinds limits hooks budget dbdamage abandon fair fair2 fail kills"
. "$REPO/experiments/local.env"

T=$(mktemp -d "${TMPDIR:-/tmp}/s1verify.XXXXXX")
trap 'rm -rf "$T"' EXIT
(cd "$REPO" && git archive "$COMMIT" experiments/first-build) | tar -x -C "$T"
FB=$T/experiments/first-build
rm -rf "$FB/verify"
cp -R "$HERE" "$FB/verify"
mkdir -p "$T/ship"
(cd "$FB" && GOOS=linux GOARCH=amd64 CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$T/ship/nextgen" ./cmd/nextgen)
(cd "$FB" && GOOS=linux GOARCH=amd64 CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$T/ship/attack" ./verify/attack)
cp -R "$FB/scripts" "$FB/examples" "$T/ship/"
K="kubectl --context $SPIKE_KCTX -n $SPIKE_NS"
COPYFILE_DISABLE=1 tar -C "$T/ship" -czf - . | $K exec -i "$POD" -- sh -c "mkdir -p $DEST/fb && tar -C $DEST/fb -xzf - 2>/dev/null"
$K exec "$POD" -- bash -c "
	cd $DEST && mkdir -p tmp
	i=1
	while [ \$i -le $STAGE1 ]; do
		NEXTGEN=$DEST/fb/nextgen TMPDIR=$DEST/tmp bash fb/scripts/stage1.sh > stage1-run\$i.log 2>&1
		echo \"stage1.sh run \$i: exit \$? (\$(grep -c '^PASS' stage1-run\$i.log) PASS)\"
		i=\$((i + 1))
	done
	for a in $ATTACKS; do
		echo \"=== attack \$a\"
		rm -rf $DEST/tmp/attack-\$a
		./fb/attack -bin $DEST/fb/nextgen -work $DEST/tmp/attack-\$a \$a 2>&1 | tee $DEST/attack-\$a.log
		rm -rf $DEST/tmp/attack-\$a
	done
"
