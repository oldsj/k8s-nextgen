#!/usr/bin/env bash
# Copy results of runs matching a prefix from the OrbStack test machine into results/, then delete them there.
cd "$(dirname "$0")/.."
for p in "$@"; do
  orb -m "${ORB_VM:?set ORB_VM to the OrbStack machine}" -u root bash -c "cd /data/results && tar c $p-* && rm -f $p-*" | tar x -C results
  orb -m "${ORB_VM:?set ORB_VM to the OrbStack machine}" -u root bash -c "cat /data/log/$p-m*.log" > results/$p.memberlog 2>/dev/null
done
