#!/usr/bin/env bash
# bcheck: open the attack's store again, with no node, and dump what the analysis needs.
set -u
BIN=${NEXTGEN:?}; WORK=${WORKDIR:?}; OUTD=${OUTDIR:?}
D=$WORK/main TOK=$WORK/tokens
mkdir -p "$OUTD"
TOKEN=$("$BIN" token add --file "$TOK" --person checker --role admin | tail -1)
rm -f "$D/nextgen.addr"
NEXTGEN_TEST_HOOKS=1 NEXTGEN_BACKUP_PERIOD=3600s "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >>"$D.out2" 2>>"$D.err2" &
PID=$!
trap 'kill -TERM $PID 2>/dev/null; wait 2>/dev/null' EXIT
i=0; until [ -f "$D/nextgen.addr" ]; do i=$((i + 1)); [ $i -gt 300 ] && exit 1; sleep 0.1; done
nx() { NEXTGEN_TOKEN=$TOKEN "$BIN" "$@" --dir "$D" 2>&1 </dev/null; }
for id in "$@"; do
	nx history --id "$id" >"$OUTD/history.$id.txt"
	nx decisions --from 1.0 --target "$id" >"$OUTD/decisions.$id.txt"
done
nx status --field last
