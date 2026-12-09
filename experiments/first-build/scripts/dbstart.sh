#!/usr/bin/env bash
# Measures a member's start after a stop that was not clean, for each database
# check (full, quick, rebuild), on databases inflated to a sizing study seed's
# size, with the log suffix since the newest log snapshot at about SUFFIXES
# entries. It also times a start after a clean stop with rebuild, which reads
# and hashes state.db. Linux, in the dev pod; it syncs heavily, so not on the
# laptop. Needs python3 (for its sqlite3 module) and perl.
#
#   NEXTGEN=/work/x/nextgen SEEDS="/work/seed/homelab.db /work/seed/1k.db" scripts/dbstart.sh
#   SUFFIXES="5000 10000"   # the default: the mean and the largest suffix at --snapshot-every 10000
#
# How the member directory is made: a fresh server, stopped; the seed's tables
# copied into its state.db under the prefix spike_ (the store never reads them,
# but every check, copy and hash does); then a log snapshot of that, and
# updates to 8 workloads, one changeset each, until the suffix is long enough,
# then kill -9. The copy of the directory at that moment is the unclean state
# each mode starts from. (Updates, not new workloads: a server with more than
# 10,000 workloads does not start, because the controllers' first scan reads
# them all within one read budget.)
set -u
BIN=${NEXTGEN:?set NEXTGEN to a nextgen binary}
SEEDS=${SEEDS:?set SEEDS to seed databases}
SUFFIXES=${SUFFIXES:-"5000 10000"}
W=$(mktemp -d "${TMPDIR:-/tmp}/dbstart.XXXXXX")
PID=""
trap '[ -n "$PID" ] && kill -9 $PID 2>/dev/null' EXIT
now() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }
TOK=$W/tokens
OWNER=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
nx() { NEXTGEN_TOKEN=$OWNER "$BIN" "$@"; }

# serve DIR FLAGS...: start and wait for the address file; sets PID.
serve() {
	local d=$1
	shift
	rm -f "$d/nextgen.addr"
	"$BIN" server --dir "$d" --tokens "$TOK" --secret-key "$d.secrets.key" --snapshot-every 1000000 "$@" >"$d.out" 2>"$d.err" &
	PID=$!
	while [ ! -f "$d/nextgen.addr" ]; do
		kill -0 $PID 2>/dev/null || { echo "server exited: $(tail -3 "$d.err")"; exit 1; }
		sleep 0.02
	done
}
stopsrv() { kill -TERM $PID; wait $PID; PID=""; }
kill9() { kill -9 $PID; wait $PID 2>/dev/null; PID=""; }
field() { nx status --dir "$1" --field "$2"; }
# upd DIR W: update workload uW in root/m, one changeset at a time, its image
# alternating, until $W/stop exists.
upd() {
	local i=0 f=$W/u$2.json
	while [ ! -f "$W/stop" ]; do
		i=$((i + 1))
		printf '{"changes":[{"op":"put","kind":"workload","name":"u%s","fields":{"image":"docker.io/library/busybox:1.%s","command":["sleep","3600"]}}]}\n' "$2" $((i % 2)) >"$f"
		nx apply -f "$f" --tenant root/m --dir "$1" >/dev/null 2>&1
	done
}
idx() { printf '%s\n' "$1" | sed 's/.*\.//'; }

for seed in $SEEDS; do
	name=$(basename "$seed" .db)
	B=$W/$name
	echo "== $name: $(du -m "$seed" | cut -f1) MB seed"
	serve "$B"
	sed 's/NAME/m/' "$(dirname "$0")/../examples/stage2/tenant.json" >"$W/t.json"
	nx apply -f "$W/t.json" --tenant root --dir "$B" >/dev/null
	stopsrv
	rm -f "$B/CLEAN" # the inflation changes state.db
	t0=$(now)
	python3 - "$B/state.db" "$seed" <<'EOF'
import re, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("ATTACH DATABASE ? AS seed", ("file:%s?mode=ro" % sys.argv[2],))
rows = db.execute("SELECT type, name, tbl_name, sql FROM seed.sqlite_master WHERE sql IS NOT NULL ORDER BY type = 'index'").fetchall()
for typ, name, tbl, sql in rows:
    if typ == "table":
        db.execute(re.sub(r"^CREATE TABLE (\w+)", r"CREATE TABLE spike_\1", sql))
        db.execute("INSERT INTO spike_%s SELECT * FROM seed.%s" % (name, name))
        db.commit()
for typ, name, tbl, sql in rows:
    if typ == "index":
        db.execute(re.sub(r"^CREATE INDEX (\w+) ON (\w+)", r"CREATE INDEX spike_\1 ON spike_\2", sql))
db.commit()
db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
db.close()
EOF
	echo "inflated state.db to $(du -m "$B/state.db" | cut -f1) MB in $(awk -v a="$t0" -v b="$(now)" 'BEGIN{printf "%.0f", b-a}') s"
	serve "$B" --db-check off
	t0=$(now)
	nx snapshot --dir "$B" >/dev/null
	snap=$(field "$B" snapshot)
	echo "log snapshot at $snap in $(awk -v a="$t0" -v b="$(now)" 'BEGIN{printf "%.1f", b-a}') s; snap/ holds $(du -m "$B/snap" | cut -f1) MB"
	for n in $SUFFIXES; do
		rm -f "$W/stop"
		for w in 1 2 3 4 5 6 7 8; do upd "$B" $w & done
		while [ $(($(idx "$(field "$B" last)") - snap)) -lt "$n" ]; do sleep 1; done
		touch "$W/stop"
		wait $(jobs -p | grep -v "^$PID\$") 2>/dev/null
		last=$(field "$B" last)
		kill9
		cp -a "$B" "$B.u$n"
		echo "suffix $(($(idx "$last") - snap)) entries (last $last); state.db $(du -m "$B/state.db" | cut -f1) MB, wal $(du -m "$B/state.db-wal" 2>/dev/null | cut -f1) MB; killed with -9"
		serve "$B" --db-check off
	done
	kill9
	for n in $SUFFIXES; do
		for mode in ${MODES:-full quick rebuild}; do
			T=$W/trial
			rm -rf "$T" "$T.out" "$T.err"
			cp -a "$B.u$n" "$T"
			sync
			t0=$(now)
			serve "$T" --db-check "$mode"
			t1=$(now)
			lastT=$(idx "$(field "$T" last)")
			while [ "$(idx "$(field "$T" applied)")" -lt "$lastT" ]; do sleep 0.05; done
			t2=$(now)
			check=$(grep -E '^database check' "$T.out")
			rb=$(grep -E '^rebuilt from' "$T.out")
			printf '%-8s suffix %5s: ready %6.2f s, caught up %6.2f s | %s %s\n' "$mode" "$n" \
				"$(awk -v a="$t0" -v b="$t1" 'BEGIN{print b-a}')" "$(awk -v a="$t0" -v b="$t2" 'BEGIN{print b-a}')" "$check" "${rb:+| $rb}"
			if [ "$mode" = rebuild ]; then
				t0=$(now)
				stopsrv
				t1=$(now)
				# A fresh copy of the cleanly stopped directory is not in the page cache
				# (measured: the first read of a fresh copy is as slow as a cold one), so
				# starting from it times the hash read cold, as after a reboot.
				rm -rf "$T.c" "$T.c.out" "$T.c.err"
				cp -a "$T" "$T.c"
				sync
				serve "$T" --db-check rebuild
				t2=$(now)
				printf '%-8s after a clean stop: stop %.2f s (sync, hash, marker); start %.2f s | %s | %s\n' rebuild \
					"$(awk -v a="$t0" -v b="$t1" 'BEGIN{print b-a}')" "$(awk -v a="$t1" -v b="$t2" 'BEGIN{print b-a}')" \
					"$(grep -E '^database check' "$T.out" | tail -1)" "$(grep -E '^last stop' "$T.out" | tail -1)"
				stopsrv
				t0=$(now)
				serve "$T.c" --db-check rebuild
				t1=$(now)
				printf '%-8s after a clean stop, cold: start %.2f s | %s | %s\n' rebuild \
					"$(awk -v a="$t0" -v b="$t1" 'BEGIN{print b-a}')" \
					"$(grep -E '^database check' "$T.c.out" | tail -1)" "$(grep -E '^last stop' "$T.c.out" | tail -1)"
				rm -rf "$T.c"
			fi
			stopsrv
		done
	done
	rm -rf "$B" "$B".u* "$W/trial"
done
rm -rf "$W"
