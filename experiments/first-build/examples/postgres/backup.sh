# The dump workload (plans/home-trial.md, C6): a looping service. The workload's command is
# sh -c "$(cat backup.sh)". It uses the Postgres image, for pg_dump, pg_restore and a scratch
# server.
#
# Every DUMP_EVERY seconds it dumps the database DB from the host pg to /dumps, keeps the
# newest KEEP dumps, and reports. Every TEST_EVERY seconds it also restores the newest dump
# into a scratch Postgres inside this sandbox, checks it and reports.
#
# Reports, today: a line in the instance's log ("dump ok ...", "restore test ok ...") and
# /dumps/report, which a person or a probe reads. A failure exits 1: the instance ends, the
# controller opens a diagnosis on the workload (R0104, the process exited after it was
# ready) and restarts it with backoff, so a failure is seen in `nextgen view`. A stalled loop
# shows only as an old /dumps/report.
#
# A file /dumps/now asks for a dump and a restore test at once; the loop removes it.
#
# Off the machine: with UPLOAD_URL set, each dump is also sent there with an HTTP POST
# (busybox wget --post-file), with the bearer token from the file UPLOAD_TOKEN_FILE. It needs
# the workload's outside entry for that host and port, and the node's half of outbound.
set -u
: "${DB:=app}" "${DUMP_EVERY:=86400}" "${TEST_EVERY:=604800}" "${KEEP:=7}" "${FIRST_AFTER:=$DUMP_EVERY}"
export PGPASSWORD="$(cat /run/secrets/pg-password)" PGHOST=pg PGUSER=postgres
D=/dumps
mkdir -p "$D"
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
report() { printf '%s %s\n' "$(now)" "$*" | tee -a "$D/report"; tail -n 50 "$D/report" > "$D/report.tmp" && mv "$D/report.tmp" "$D/report"; }
failed() { report "FAILED: $*"; exit 1; }

dump() {
	name=$DB-$(date -u +%Y%m%dT%H%M%SZ).dump
	pg_dump -Fc -d "$DB" -f "$D/.partial" 2>"$D/.err" || failed "dump: $(tail -1 "$D/.err")"
	sync "$D/.partial" && mv "$D/.partial" "$D/$name" && sync "$D" || failed "dump: keeping $name"
	tables=$(pg_restore -l "$D/$name" | grep -c ' TABLE DATA ')
	ls -1 "$D"/"$DB"-*.dump | sort -r | tail -n +$((KEEP + 1)) | xargs -r rm -f
	report "dump ok $name $(wc -c < "$D/$name") bytes, $tables tables; $(ls -1 "$D"/"$DB"-*.dump | wc -l) kept"
	if [ -n "${UPLOAD_URL:-}" ]; then
		wget -q -O /dev/null --header "Authorization: Bearer $(cat "${UPLOAD_TOKEN_FILE:?}")" \
			--post-file "$D/$name" "$UPLOAD_URL/$name" 2>"$D/.err" || failed "upload of $name: $(tail -1 "$D/.err")"
		report "upload ok $name"
	fi
}

# restore_test restores the newest dump into a scratch Postgres on this sandbox's own
# filesystem, listening on a socket only, and checks that every table the dump holds data for
# is there. It reports the tables and their rows.
restore_test() {
	newest=$(ls -1 "$D"/"$DB"-*.dump 2>/dev/null | sort | tail -1)
	[ -n "$newest" ] || failed "restore test: no dump in $D"
	S=/tmp/scratch
	rm -rf "$S" && mkdir -p "$S" && chown postgres "$S"
	gosu postgres initdb -D "$S/data" -U postgres -A trust >/dev/null || failed "restore test: initdb"
	gosu postgres pg_ctl -D "$S/data" -l "$S/log" -w -o "-c listen_addresses='' -c unix_socket_directories=$S -c shared_buffers=16MB -c max_connections=5 -c fsync=off" start >/dev/null ||
		failed "restore test: the scratch server did not start: $(tail -2 "$S/log")"
	ok=1
	PGHOST=$S createdb -U postgres "$DB" || ok=0
	PGHOST=$S pg_restore -U postgres -d "$DB" --no-owner "$newest" 2>"$S/restore.err" || ok=0
	want=$(pg_restore -l "$newest" | grep ' TABLE DATA ' | awk '{print $(NF-1)}' | sort)
	got=$(PGHOST=$S psql -U postgres -d "$DB" -Atc "select tablename from pg_tables where schemaname='public' order by 1")
	rows=$(for t in $got; do printf '%s %s, ' "$t" "$(PGHOST=$S psql -U postgres -d "$DB" -Atc "select count(*) from \"$t\"")"; done)
	err=$(tail -1 "$S/restore.err")
	gosu postgres pg_ctl -D "$S/data" -m fast -w stop >/dev/null
	rm -rf "$S"
	[ "$ok" = 1 ] || failed "restore test of $(basename "$newest"): $err"
	[ "$want" = "$(echo "$got" | sort)" ] || failed "restore test of $(basename "$newest"): the dump has tables [$(echo $want)], the restore [$(echo $got)]"
	report "restore test ok $(basename "$newest"): ${rows%, }"
}

report "started: dump every ${DUMP_EVERY}s, restore test every ${TEST_EVERY}s, keep $KEEP"
next_dump=$(( $(date +%s) + FIRST_AFTER ))
next_test=$(( next_dump + 1 ))
while :; do
	t=$(date +%s)
	if [ -e "$D/now" ]; then rm -f "$D/now"; dump; restore_test; fi
	if [ "$t" -ge "$next_dump" ]; then dump; next_dump=$(( t + DUMP_EVERY )); fi
	if [ "$t" -ge "$next_test" ]; then restore_test; next_test=$(( t + TEST_EVERY )); fi
	sleep 5
done
