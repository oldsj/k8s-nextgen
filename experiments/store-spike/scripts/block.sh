#!/usr/bin/env bash
# block.sh FILE: inside our half-hour lock slot, run each line of FILE (a shell command, normally scripts/run.sh ...)
# (AT_HOUR=03 waits for 03:00) while at least LEFT_MIN (default 4) minutes of the slot remain; then release.
cd "$(dirname "$0")/.."
left=${LEFT_MIN:-4}
until [ "$(date +%H)" = "${AT_HOUR:-$(date +%H)}" ] && [ $((10#$(date +%M))) -lt 29 ]; do sleep 10; done
./scripts/lock.sh acquire; date
while read -r line; do
  [ -z "$line" ] && continue
  m=$((10#$(date +%M)))
  if [ $m -ge $((29-left)) ] || [ $m -ge 30 ]; then echo "SKIPPED (slot ending): $line"; continue; fi
  echo ">>> $line"
  eval "$line" < /dev/null 2>&1 | grep -vE "^  (digests|ckpt_|entry_bytes_)" | cut -c1-400
done < "$1"
./scripts/lock.sh release; date
