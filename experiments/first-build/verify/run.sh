#!/usr/bin/env bash
# Reruns the independent verifier's attacks on stage 1 (verify/REPORT.md) and stage 2
# (verify/REPORT-stage2.md) in the dev pod.
#
#   experiments/first-build/verify/run.sh fairsim fail writers     # some attacks
#   experiments/first-build/verify/run.sh all                      # every attack
#   COMMIT=f718474 experiments/first-build/verify/run.sh all       # the code at a commit (default f718474)
#   STAGE1=3 experiments/first-build/verify/run.sh                 # scripts/stage1.sh three times
#
# Stage 2 (REPORT-stage2.md) was verified at b74e4da:
#
#   COMMIT=b74e4da DEST=/work/verify2 STAGE2=3 experiments/first-build/verify/run.sh stage2
#
# STAGE2=n runs scripts/stage2.sh n times, with the source tree beside it so step 8 builds.
# "stage2" names every stage 2 attack. Names that match a file verify/stage2/NAME.sh (rate,
# pause, step7crash) run that shell attack; the others run the Go driver. A shell attack takes
# CASES=... from the environment, passed through as STAGE2_CASES.
#
# It exports the commit with git archive into a temporary directory outside the repository,
# adds this folder (verify/) to it, cross-compiles nextgen and the attack driver for
# linux/amd64 with nice -n 19 go build -p 2, copies them into the pod with one kubectl exec,
# and runs everything there with a second. Context, namespace and pod come from
# experiments/local.env (SPIKE_KCTX, SPIKE_NS) and POD (default first-build-dev).
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../../.." && pwd)
COMMIT=${COMMIT:-f718474}
POD=${POD:-first-build-dev}
DEST=${DEST:-/work/stage1-verify}
STAGE1=${STAGE1:-0}
STAGE2=${STAGE2:-0}
STAGE2_CASES=${STAGE2_CASES:-}
ATTACKS="$*"
[ "$ATTACKS" = all ] && ATTACKS="fairsim fairsim2 fixes reqid writers kinds limits hooks budget dbdamage abandon fair fair2 fail kills"
[ "$ATTACKS" = stage2 ] && ATTACKS="proto readflood rate pause step7crash limits reqid fairsim fairsim2 fairtreesim fairtree dbdamage2"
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
cp -R "$FB/scripts" "$FB/examples" "$HERE/stage2" "$T/ship/"
# Step 8 of stage2.sh rebuilds nextgen from source with a renamed field, so the tree goes too.
mkdir -p "$T/ship/src" && (cd "$FB" && tar -cf - --exclude ./verify .) | tar -x -C "$T/ship/src"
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
	i=1
	while [ \$i -le $STAGE2 ]; do
		NEXTGEN=$DEST/fb/nextgen TMPDIR=$DEST/tmp bash fb/src/scripts/stage2.sh > stage2-run\$i.log 2>&1
		echo \"stage2.sh run \$i: exit \$? (\$(grep -c '^PASS' stage2-run\$i.log) PASS)\"
		i=\$((i + 1))
	done
	for a in $ATTACKS; do
		echo \"=== attack \$a\"
		rm -rf $DEST/tmp/attack-\$a
		if [ -f fb/stage2/\$a.sh ]; then
			${STAGE2_CASES:+CASES='$STAGE2_CASES'} NEXTGEN=$DEST/fb/nextgen TMPDIR=$DEST/tmp bash fb/stage2/\$a.sh 2>&1 | tee $DEST/attack-\$a.log
		else
			./fb/attack -bin $DEST/fb/nextgen -work $DEST/tmp/attack-\$a \$a 2>&1 | tee $DEST/attack-\$a.log
		fi
		rm -rf $DEST/tmp/attack-\$a
	done
"
