#!/usr/bin/env bash
# Runs several run.sh cases in one lock hold. Each argument is one quoted case, e.g. "A 5k write rows A-5k-w".
set -euo pipefail
cd "$(dirname "$0")"
source ../../local.env
K="kubectl --context $SPIKE_KCTX -n $SPIKE_NS"
source ./lock.sh; take_lock; trap release_lock EXIT
for c in "$@"; do LOCKED=1 ./run.sh $c; done
