#!/bin/bash
# Typed references, slice 4: a store made by an earlier build of release 3 (plans/typed-
# references.md, decision 13: SeedPins[3] rewritten at each slice; "Build log: slice 4",
# Shortcuts: "what it does with such a store was not run"). Each case prints HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen NEXTGEN_S3=/path/to/nextgen-029e125 W=/empty/dir \
#     bash verify/attack/typed-refs-slice4-older.sh
#
# S1  a store made by the slice 3 build (commit 029e125: release 3, the earlier pin, no node
#     kind), with a gateway on node n1 and n1 enrolled, started under this build: it exits
#     non-zero before the API opens, says why, and every file of the store directory is byte
#     for byte the same; the slice 3 build still serves it after.
# S2  this build's store started under the slice 3 build: refused, the store unchanged.
. "$(dirname "$0")/typed-refs-slice4-common.sh"
: "${NEXTGEN_S3:?give NEXTGEN_S3, a build of commit 029e125}"
R4=$NEXTGEN
sums() { (cd "$1" && find . -type f ! -name lock -print0 | sort -z | xargs -0 shasum -a 256); }
# try BIN DIR: start BIN on DIR for up to 10 s; sets RC (exit code, or "running"), and whether
# the API opened (API=yes/no). Output appended to DIR.try.out.
try() {
	rm -f "$2/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$1" server --dir "$2" --tokens "$TOK" --secret-key "$2.secrets.key" >>"$2.try.out" 2>&1 &
	local sp=$! i
	for i in $(seq 1 100); do kill -0 $sp 2>/dev/null || break; [ -f "$2/nextgen.addr" ] && break; sleep 0.1; done
	if [ -f "$2/nextgen.addr" ]; then API=yes; else API=no; fi
	if kill -0 $sp 2>/dev/null; then RC=running; kill -TERM $sp; wait $sp; else wait $sp; RC=$?; fi
}

say "== S1: a slice 3 store under this build"
NEXTGEN=$NEXTGEN_S3
S=$W/s3
start "$S" || exit 2
cs root "$(gw edge n1 192.0.2.10)"
committed || { say "setup refused: $OUT"; exit 2; }
tenant demo >/dev/null
stop
sums "$S" >"$W/before.sums"
NB=$("$R4" log read --dir "$S" --from 1 2>/dev/null | grep -c '"entry":')
n0=$(wc -l <"$S.try.out" 2>/dev/null || echo 0)
try "$R4" "$S"
[ "$RC" != 0 ] && [ "$RC" != running ] && held "S1 this build exits $RC on the slice 3 store" || bad "S1 this build on the slice 3 store: exit $RC"
[ "$API" = no ] && held "S1b no API opened" || bad "S1b the API opened on the slice 3 store"
MSG=$(tail -n +$((n0 + 1)) "$S.try.out" | grep -v '^raft' | grep -v '^$')
say "$MSG" | sed 's/^/     /' | head -20
say "$MSG" | grep -Eq 'P0507|seed|pin' && held "S1c the refusal says why: $(say "$MSG" | grep -E 'P0507|seed|pin' | head -1 | cut -c1-300)" || bad "S1c the refusal does not name the seed: $(say "$MSG" | tail -2 | tr '\n' '|')"
sums "$S" >"$W/after.sums"
NA=$("$R4" log read --dir "$S" --from 1 2>/dev/null | grep -c '"entry":')
[ "$NA" = "$NB" ] && held "S1d the store holds the same $NA entries" || bad "S1d entries $NB before, $NA after"
if diff "$W/before.sums" "$W/after.sums" >"$W/sums.diff"; then held "S1e every file of the store directory is byte for byte the same"; else
	note "S1e files that changed: $(grep '^>' "$W/sums.diff" | awk '{print $3}' | tr '\n' ' ')"
	bad "S1e the refused start changed files of the store directory: $(grep '^>' "$W/sums.diff" | awk '{print $3}' | tr '\n' ' ')"
fi
NEXTGEN=$NEXTGEN_S3
start "$S" && held "S1f the slice 3 build still starts on its store" || bad "S1f the slice 3 build no longer starts: $(tail -3 "$S.err" | tr '\n' '|')"
nx get gateway edge --tenant root --field node
[ "$OUT" = n1 ] && held "S1g and serves it (gateway edge on n1)" || bad "S1g get gateway edge: $OUT"
stop

say "== S2: this build's store under the slice 3 build"
NEXTGEN=$R4
S4=$W/s4
start "$S4" || exit 2
cs root "$(gw edge n1 192.0.2.10)"
stop
sums "$S4" >"$W/before4.sums"
n0=$(wc -l <"$S4.try.out" 2>/dev/null || echo 0)
try "$NEXTGEN_S3" "$S4"
[ "$RC" != 0 ] && [ "$RC" != running ] && [ "$API" = no ] && held "S2 the slice 3 build refuses this build's store (exit $RC): $(tail -n +$((n0 + 1)) "$S4.try.out" | grep -v '^raft' | grep -v '^$' | tail -2 | cut -c1-300 | tr '\n' '|')" || bad "S2 the slice 3 build on this store: exit $RC, API $API"
sums "$S4" >"$W/after4.sums"
diff "$W/before4.sums" "$W/after4.sums" >/dev/null && held "S2b the store is byte for byte the same" || bad "S2b the store changed: $(diff "$W/before4.sums" "$W/after4.sums" | grep '^>' | awk '{print $3}' | tr '\n' ' ')"
start "$S4" && held "S2c this build still starts on its store" || bad "S2c this build no longer starts"
stop
summary
