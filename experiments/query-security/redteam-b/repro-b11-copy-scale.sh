#!/bin/bash
# B11 (final retest): the read copy's cost as the store grows. Pads a copy of
# the fixture to 170 MB and 1.7 GB in $BIG (a disk directory, needs ~4 GB),
# then: one VACUUM INTO (the builder's refresh) while a WAL writer runs; and
# the periodic copy at 170 MB with alice's 4 slots busy, at a 1 s period and
# at 250 ms (a copy longer than its period, as 1.7 GB is at 1 s).
. "$(dirname "$0")/lib3.sh"
BIG=${BIG:-/var/tmp/qs-rtb-big}; mkdir -p "$BIG"; trap 'rm -rf "$W" "$BIG"' EXIT
cp "$QS_DB" "$BIG/s.db"
for mb in 170 1700; do
  QS_DB="$BIG/s.db" "$W/h3" grow -mb $mb
  QS_DB="$BIG/s.db" "$W/h3" copyonce -journal wal
  if [ $mb = 170 ]; then for p in 1s 250ms; do cp "$BIG/s.db" "$BIG/p$p.db"; QS_DB="$BIG/p$p.db" "$W/h3" storehold -journal wal -mech copy -period $p -k 4 -for 8s | grep -v ' wal='; done; rm -f "$BIG"/p*; fi
done
