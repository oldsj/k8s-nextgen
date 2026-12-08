#!/usr/bin/env bash
# Reruns the key result: three-member B1 at 2,000 decisions/s for 5 minutes, 5,000-node envelope.
# Needs: experiments/local.env, the StatefulSet from deploy.sh, and the seed files (see README in the note).
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/lock.sh acquire
trap './scripts/lock.sh release' EXIT
./scripts/run.sh rerun-b1-2000 3 5k --steps 2000:300 --deadline 10m | grep -E "==|r2000"
