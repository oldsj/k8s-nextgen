#!/bin/bash
# batch.sh "step1" "step2" ... : run steps in order inside one benchmark-lock hold; skip remaining steps after 22 minutes.
T0=$(date +%s)
for st in "$@"; do
  if [ $(( $(date +%s) - T0 )) -gt 1320 ]; then echo "SKIPPED (time): $st"; continue; fi
  echo "### $st ($(date +%T))"; bash -c "$st"
done
echo "BATCH-END $(( $(date +%s) - T0 ))s"
