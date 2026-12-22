#!/usr/bin/env bash
# waits13.sh W: on a copy of carry.sh's carried store (W/c1), release 13 with a fake node held
# to protocol 16: what controller:backups says it waits for, for each volume; then a volume made
# under release 13; then release 12's own words for the same volumes (W/r12.waits, if kept).
set -u
S13=${S13:?} W=${1:?}
. "$S13/scripts/lib.sh"
NEW=$B/ng13
c=$W/c5b
rm -rf "$c" "$c.out" "$c.err" "$W/agent5b" "$W/agent5b.log"
cp -Rp "$W/c1" "$c"
cp -Rp "$W/agent" "$W/agent5b"
start "$c" "$NEW" || die "the start: exit $CODE"
fake "$c" "$NEW" "$W/agent5b" --protocol 10-16
sleep 5
must "$c" "$NEW" apply -f "$W/new.json" --tenant a --no-wait
sleep 5
nx "$c" "$NEW" waits
say "$OUT" | grep 'controller:backups' | sed 's/^ *//; s/controller:backups [a-z]* [0-9a-f-]*: //' | cut -c1-330
nx "$c" "$NEW" node fake-a --field session
say "the node's session: $(say "$OUT" | cut -c1-200)"
grep -c '"set"' "$W/agent5b.log" | sed 's/^/lines of the fake node log that hold "set": /'
must "$c" "$NEW" status
say "$(say "$OUT" | grep -E '^(undeclared_reads|failed_entries|cluster_version)' | tr '\n' ' ')"
nx "$c" "$NEW" problems --tenant a
say "problems in a (exit $CODE): $(say "$OUT" | head -4 | tr '\n' '|' | cut -c1-300)"
stopnode
stop
