#!/bin/bash
# Typed references, slice 2: an older store (plans/typed-references.md, decisions 12 and 13;
# "What an independent verifier should attack", item 9). Each case prints HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen NEXTGEN_R2=/path/to/nextgen-r2 W=/empty/dir bash verify/attack/typed-refs-slice2-older.sh
#   SHIM=/dir/with/gnu-stat-and-sha256sum ...   (backup.sh needs GNU stat -c and sha256sum;
#                                                 on macOS give a directory of shims)
#
# O. A release 2 store, with pg placed on the fake node, started under this build: refused
#    before serving, every file of the store directory byte for byte the same, the plan naming
#    each changed field of workload and placement and (since slice 3) no removed R0303; release 2 still
#    serves it afterwards.
# B. A backup the release 2 server made (scripts/home-trial/backup.sh), restored by this build:
#    refused the same way, or the restored store refused at start.
# N. This build's store opened by the release 2 binary: refused, the store unchanged.
. "$(dirname "$0")/typed-refs-slice2-common.sh"
: "${NEXTGEN_R2:?give NEXTGEN_R2, a release 2 binary}"
R3=$NEXTGEN
# sums DIR: one line per file below DIR, its SHA-256 and path; the lock file left out.
sums() { (cd "$1" && find . -type f ! -name lock -print0 | sort -z | xargs -0 shasum -a 256); }

say "== O: a release 2 store under this build"
NEXTGEN=$NEXTGEN_R2
D2=$W/r2
start "$D2" || exit 2
tenant demo >/dev/null
secretset pgpass demo pw
cs demo "$(P volume db "$V")" "$(P workload pg "$(wl "[$(m db /data)]" "[$(s pgpass /run/secrets/pgpass)]")")"
committed || { say "setup refused: $OUT"; exit 2; }
FAKEBIN=$NEXTGEN_R2 fake "$D2.f" "pg=ok"
waitlog "$D2.f/log" '^volume demo/db attached$' 30 || note "no attach: $(tail -3 "$D2.f/log")"
sleep 2
stopfake
nx status --field cluster_version
note "release 2's store at cluster version $OUT"
# A backup while it runs.
mkdir -p "$W/agent" "$W/backups"
BOUT=$(PATH=${SHIM:+$SHIM:}$PATH NEXTGEN_TOKEN=$TOKEN_owner bash "$ROOT/scripts/home-trial/backup.sh" --target "$W/backups" --dir "$D2" --tokens "$TOK" \
	--agent-dir "$W/agent" --secret-key "$D2.secrets.key" --bin "$NEXTGEN_R2" 2>&1)
BK=$(ls -d "$W"/backups/nextgen-* 2>/dev/null | tail -1)
[ -n "$BK" ] || note "backup.sh made no backup: $(say "$BOUT" | tail -3)"
stop
sums "$D2" >"$W/before.sums"
rm -rf "$W/r2.before"
cp -Rp "$D2" "$W/r2.before"
n0=$(wc -l <"$D2.out" | tr -d ' ')
rm -f "$D2/nextgen.addr"
NEXTGEN_TEST_HOOKS=1 "$R3" server --dir "$D2" --tokens "$TOK" --secret-key "$D2.secrets.key" >>"$D2.out" 2>>"$D2.err" &
SP=$!
for i in $(seq 1 100); do kill -0 $SP 2>/dev/null || break; sleep 0.1; done
if kill -0 $SP 2>/dev/null; then kill -9 $SP; wait $SP; bad "O1 this build still runs on the release 2 store after 10 s"; else wait $SP; C=$?; [ "$C" != 0 ] && held "O1 this build exits $C on the release 2 store" || bad "O1 this build exited 0"; fi
[ -f "$D2/nextgen.addr" ] && bad "O2 the API opened on the release 2 store" || held "O2 no API opened"
PLAN=$(tail -n +$((n0 + 1)) "$D2.out")
say "$PLAN" | sed 's/^/     /'
sums "$D2" >"$W/after.sums"
if diff "$W/before.sums" "$W/after.sums" >"$W/sums.diff"; then held "O3 every file of the store directory is byte for byte the same ($(wc -l <"$W/after.sums" | tr -d ' ') files)"; else
	files=$(grep '^>' "$W/sums.diff" | awk '{print $3}' | tr '\n' ' ')
	sqlite3 "file:$W/r2.before/state.db?immutable=1" .dump >"$W/before.dump"
	sqlite3 "file:$D2/state.db?immutable=1" .dump >"$W/after.dump"
	"$R3" log read --dir "$W/r2.before" --from 1 >"$W/before.log" 2>&1
	"$R3" log read --dir "$D2" --from 1 >"$W/after.log" 2>&1
	bad "O3 the refused start changed $files; state.db rows that differ: $(diff "$W/before.dump" "$W/after.dump" | grep '^[<>]' | cut -c1-160 | head -6 | tr '\n' '|'); log read lines $(wc -l <"$W/before.log" | tr -d ' ') before, $(wc -l <"$W/after.log" | tr -d ' ') after, store entries $(grep -c '"entry":' "$W/before.log") and $(grep -c '"entry":' "$W/after.log")"
fi
n=$(say "$PLAN" | grep -c 'error\[P0508\] ~ \(mounts\|secrets\)')
[ "$n" = 4 ] && held "O4 the plan names four sub-field changes (workload's and placement's mounts and secrets)" || bad "O4 $n sub-field lines"
say "$PLAN" | grep -q 'P0514.*R0303' && bad "O5 the plan names R0303's removal, which slice 3 restored: $(say "$PLAN" | grep R0303)" || held "O5 the plan names no removal of R0303 (restored in slice 3)"
say "$PLAN" | grep -q 'kind workload revision' && say "$PLAN" | grep -q 'kind placement revision' && held "O6 the plan groups the lines under each kind (workload, volume, placement)" || bad "O6 the plan does not name the kinds"
NEXTGEN=$NEXTGEN_R2
start "$D2" || bad "O7 release 2 no longer starts on its store"
nx get workload pg --tenant demo --field image
[ "$CODE" = 0 ] && held "O7 release 2 still serves its store" || bad "O7 release 2 reads: $OUT"
stop

say "== B: a release 2 backup restored by this build"
if [ -n "$BK" ]; then
	RD=$W/restored
	ROUT=$("$R3" restore --from "$BK" --secret-key "$D2.secrets.key" --dir "$RD/server" --tokens "$RD/tokens" 2>&1)
	RC=$?
	note "restore exits $RC: $(say "$ROUT" | tail -4 | tr '\n' '|')"
	if [ "$RC" = 0 ]; then
		n0=0
		NEXTGEN_TEST_HOOKS=1 "$R3" server --dir "$RD/server" --tokens "$RD/tokens" --secret-key "$D2.secrets.key" >"$RD.out" 2>"$RD.err" &
		SP=$!
		for i in $(seq 1 100); do kill -0 $SP 2>/dev/null || break; sleep 0.1; done
		if kill -0 $SP 2>/dev/null; then kill -9 $SP; wait $SP; bad "B1 this build serves the restored release 2 store"; else wait $SP; held "B1 restore wrote the store; this build refuses it at start: $(grep -c 'P0508' "$RD.out") P0508 lines"; fi
	else
		say "$ROUT" | grep -q 'P0508' && held "B1 restore refuses the release 2 backup, naming P0508" || held "B1 restore refuses the release 2 backup (exit $RC)"
		[ -e "$RD/server/state.db" ] && bad "B2 a refused restore left a store at $RD/server" || held "B2 the refused restore left no store ($(ls "$RD/server" 2>/dev/null | tr '\n' ' '))"
	fi
else
	note "B not run: no backup"
fi

say "== N: this build's store under release 2"
NEXTGEN=$R3
D3=$W/r3
start "$D3" || exit 2
tenant demo >/dev/null
secretset pgpass demo pw
cs demo "$(P volume db "$V")" "$(P workload pg "$(wl "[$(m db /data)]" "[$(s pgpass /run/secrets/pgpass)]")")"
committed || { say "setup refused: $OUT"; exit 2; }
stop
sums "$D3" >"$W/before3.sums"
rm -f "$D3/nextgen.addr"
NEXTGEN_TEST_HOOKS=1 "$NEXTGEN_R2" server --dir "$D3" --tokens "$TOK" --secret-key "$D3.secrets.key" >"$D3.r2out" 2>"$D3.r2err" &
SP=$!
for i in $(seq 1 100); do kill -0 $SP 2>/dev/null || break; sleep 0.1; done
if kill -0 $SP 2>/dev/null; then
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN_R2" get workload pg --tenant demo --dir "$D3" 2>&1)
	kill -TERM $SP; wait $SP
	bad "N1 release 2 serves this build's store; get workload pg reads: $(say "$OUT" | head -12 | tr '\n' '|')"
else
	wait $SP
	held "N1 release 2 refuses this build's store: $(cat "$D3.r2out" "$D3.r2err" | grep -v '^$' | tail -2 | tr '\n' '|')"
fi
sums "$D3" >"$W/after3.sums"
diff "$W/before3.sums" "$W/after3.sums" >/dev/null && held "N2 the store is byte for byte the same after" || bad "N2 the store changed: $(diff "$W/before3.sums" "$W/after3.sums" | head -4)"
NEXTGEN=$R3
start "$D3" || bad "N3 this build no longer starts on its store"
nx get workload pg --tenant demo --field image
[ "$CODE" = 0 ] && held "N3 this build still serves its store" || bad "N3: $OUT"
stop
summary
