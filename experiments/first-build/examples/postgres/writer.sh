# A client of pg (plans/home-trial.md, C6): it inserts one row at a time, and prints
# "ack N" only after Postgres has acknowledged the commit (synchronous_commit on). The
# workload's command is sh -c "$(cat writer.sh)"; it calls pg and reads the same password.
export PGPASSWORD="$(cat /run/secrets/pg-password)" PGHOST=pg PGUSER=postgres
until psql -d app -qc 'create table if not exists acks (n int primary key, at timestamptz default now())' 2>/dev/null; do sleep 1; done
i=$(psql -d app -Atc 'select coalesce(max(n), 0) from acks')
echo "writer: from $i"
while :; do
	i=$((i + 1))
	if psql -d app -qc "insert into acks (n) values ($i)" 2>/dev/null; then
		echo "ack $i"
	else
		# The commit may have landed with its acknowledgement lost: read where the table is,
		# rather than retry the same row into a duplicate key. Such a row is in the table and
		# was never acknowledged; the gate counts acknowledged rows only.
		echo "fail $i"
		sleep 0.5
		j=$(psql -d app -Atc 'select coalesce(max(n), 0) from acks' 2>/dev/null) && i=$j || i=$((i - 1))
	fi
done
