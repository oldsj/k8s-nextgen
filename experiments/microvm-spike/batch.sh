#!/bin/bash
# batch.sh "step1" "step2" ... : run steps in order inside one benchmark-lock hold; skip remaining steps after 22 minutes.
T0=$(date +%s)
for st in "$@"; do
  if [ $(( $(date +%s) - T0 )) -gt 1320 ]; then echo "SKIPPED (time): $st"; continue; fi
  g=$(du -sm /work | cut -f1); if [ $g -ge 6144 ]; then echo "SKIPPED (du ${g} MiB): $st"; continue; fi
  echo "### $st ($(date +%T), /work ${g} MiB)"; bash -c "$st"
done
echo "BATCH-END $(( $(date +%s) - T0 ))s"
