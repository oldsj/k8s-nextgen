# Postgres as an ordinary service on a Pinned volume (plans/home-trial.md, C6).
# The workload's command is: sh -c "$(cat pg.sh)". It runs the image's entrypoint, which makes
# the cluster on first start with the password from POSTGRES_PASSWORD_FILE, then Postgres.
#
# Memory. Running out of memory ends the whole sandbox, so the settings keep every backend
# small, for a limit of 512 MiB: shared_buffers a quarter of it, ten connections, a
# small work_mem, one autovacuum worker.
#
# Stop. The agent sends SIGTERM, then SIGKILL after stop_grace. To Postgres, SIGTERM is a
# smart shutdown, which waits for every client to disconnect; the image asks for SIGINT (a
# fast shutdown) through STOPSIGNAL, which the agent does not read. So this shell turns the
# agent's SIGTERM into SIGINT: clients are disconnected, a shutdown checkpoint is written,
# and the next start needs no recovery.
docker-entrypoint.sh postgres \
	-c listen_addresses='*' \
	-c max_connections=10 \
	-c superuser_reserved_connections=2 \
	-c shared_buffers=128MB \
	-c work_mem=4MB \
	-c maintenance_work_mem=32MB \
	-c temp_buffers=4MB \
	-c autovacuum_max_workers=1 \
	-c max_wal_size=256MB \
	-c min_wal_size=64MB \
	-c huge_pages=off \
	-c synchronous_commit=on \
	-c fsync=on &
p=$!
trap 'echo "SIGTERM: a fast shutdown"; kill -INT "$p" 2>/dev/null' TERM
while :; do wait "$p"; s=$?; kill -0 "$p" 2>/dev/null || break; done
echo "postgres exited $s"
exit "$s"
