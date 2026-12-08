#!/usr/bin/env bash
# One lock hold for the B3 and B8 reruns (committed binary). Specs are "RUN KILL_AFTER_S -- member-args...".
cd "$(dirname "$0")/.."
scripts/lockc.sh take
for spec in "$@"; do
  m=$((10#$(date +%M))); if [ $m -gt 20 ]; then echo "skip $spec"; continue; fi
  echo "$(date +%T) start $spec"
  scripts/runb.sh $spec
done
scripts/lockc.sh release; echo "released $(date +%T)"
