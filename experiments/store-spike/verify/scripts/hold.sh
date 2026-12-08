#!/usr/bin/env bash
# One lock hold in the store slice: runs each spec "NAME MEMBERS DBLOC member-args..." while time allows, then releases.
cd "$(dirname "$0")/.."
scripts/lockc.sh take
for spec in "$@"; do
  m=$((10#$(date +%M)))
  if [ $m -gt 21 ]; then echo "skipping $spec: no time left in the slice"; continue; fi
  set -- $spec; name=$1; members=$2; loc=$3; shift 3
  echo "$(date +%H:%M:%S) start $name"
  DBLOC=$loc scripts/runc.sh $name $members --steps 2000:120 --deadline 5m "$@"
done
scripts/lockc.sh release
echo "released $(date +%H:%M:%S)"
