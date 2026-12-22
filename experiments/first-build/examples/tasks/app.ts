// The walk's application (plans/one-application.md, "The application" and slice W0): a public
// to-do list, its server and its Postgres, two volumes, two generated secrets, one private
// route. The application page's example: the bundle carries it and a reader copies it. tasks.ts and
// tasks-upgraded.ts declare it with one image or the other; scripts/oneapp uses it for W0.0,
// the hints and the checks.
//
// Before it is applied, in the same tenant (the values are generated and never typed):
//   sudo nextgen secret generate tasks-db password --tenant root/home
//   sudo nextgen secret generate tasks secret --tenant root/home
// and the node must hold a volume group (hints/2.md says how today).
//
// What this says that the application's compose example does not (W0.0 prints this list):
//   - each image by digest, where the example names a tag (vikunja/vikunja, postgres:18);
//   - the user each runs as, never root: 1000:1000 for the server (the image's own USER 1000),
//     70:70 for Postgres (the alpine image's postgres user), where the example runs Postgres's
//     entrypoint as root, which then drops to its own user;
//   - the size and class of each volume, where the example binds two folders of the host;
//   - the call from the server to the database, where the example's services share a network
//     and reach each other by name with nothing declared;
//   - the two passwords as secrets delivered as files, read through _FILE variables, where the
//     example writes "changeme" and "a super secure random secret" into the environment;
//   - a memory limit for each, and how long each may take to be ready (the first start makes the
//     database and migrates it), where the example has a health check and depends_on;
//   - Postgres's start command: the image's entrypoint run by a shell that turns the agent's
//     SIGTERM into SIGINT (examples/postgres/pg.sh), since the node does not read the image's
//     STOPSIGNAL; the example relies on Docker reading it;
//   - the password step in that command: at every start on data that is already there, Postgres
//     sets its role's password from the secret's file before it serves, so a rotation is the one
//     command `nextgen secret generate tasks-db password` (plans/one-application.md, decision 6),
//     where the example's Postgres reads its password only when it first makes its data;
//   - the route, its name and that it is private and for members, where the example publishes
//     port 3456 on every address of the host;
//   - Postgres 17.12 as the build already runs it, where the example names Postgres 18 and mounts
//     /var/lib/postgresql (18's layout); the data folder here is 17's, /var/lib/postgresql/data.
import images from "./images.json";

const db = "tasks-db";
const host = "tasks.home.internal";
// The database's password, as a file both workloads are given. A rotation writes a new version of
// the secret and restarts both; the database takes it at its next start (the password step below).
const dbPassword = "/run/secrets/db-password";

// The password step (plans/one-application.md, decision 6). On data that is already there, the
// image's entrypoint never reads the password file again, so after a new version of the secret
// Postgres would keep the old password and refuse the server. So, before the server starts:
//   1. Postgres is started on a socket in a folder of this instance's own (mktemp -d, mode 0700),
//      with no TCP listener, and with no statement written to its log, even one that fails;
//   2. psql connects over that socket (the image's local rule needs no password), reads the
//      password from the secret's file itself (\set from `cat FILE`: the shell and cat are given
//      the file's name, never its content), and sets the role's password to it, stored as SCRAM;
//      psql reports an error in its terse form, which never quotes the statement;
//   3. that Postgres is stopped, and the entrypoint starts the server as before, with no password
//      file named in its environment: on data that is there it needs none.
// So the value goes from the file to psql to Postgres over the socket, and into no argument, no
// environment and no line of output. A start that cannot set it exits 1 and serves nothing, and
// says why in words that hold no value; the node then opens a diagnosis on the workload.
// On the first start the entrypoint makes the data with the same file, as the image documents.
// Cost: one more start and stop of Postgres at every start on data that is there, a few seconds.
const passwordStep = `if [ -s "$PGDATA/PG_VERSION" ]; then
	[ -s ${dbPassword} ] || { echo "password step: the secret's file ${dbPassword} is missing or empty: not serving"; exit 1; }
	sock=$(mktemp -d) || exit 1
	pg_ctl -D "$PGDATA" -s -w -t 120 -o "-c listen_addresses='' -c unix_socket_directories=$sock -c log_statement=none -c log_min_error_statement=panic -c log_min_duration_statement=-1" start ||
		{ echo "password step: Postgres did not start on its socket: not serving"; exit 1; }
	psql -X -q -w -h "$sock" -U "$POSTGRES_USER" -d postgres -v ON_ERROR_STOP=1 -v role="$POSTGRES_USER" <<'SQL'
\\set VERBOSITY terse
\\set SHOW_CONTEXT never
SET log_statement = 'none';
SET log_min_error_statement = 'panic';
SET log_min_duration_statement = -1;
SET password_encryption = 'scram-sha-256';
\\set pw \`cat ${dbPassword}\`
ALTER ROLE :"role" PASSWORD :'pw';
SQL
	rc=$?
	pg_ctl -D "$PGDATA" -s -w -m fast stop
	rmdir "$sock" 2>/dev/null
	[ "$rc" = 0 ] || { echo "password step: the role's password was not set from the secret (psql exited $rc): not serving"; exit 1; }
	echo "password step: the role's password is the secret's present version, set over a socket of this instance's own before serving"
	unset POSTGRES_PASSWORD_FILE
fi
`;

// pg is examples/postgres/pg.sh without its comment, with two settings changed for a limit of
// 384 MiB and the server's pool of ten: max_connections 20 (was 10), shared_buffers 96MB (was 128MB),
// and the password step before it.
const pg = `${passwordStep}docker-entrypoint.sh postgres \\
	-c listen_addresses='*' \\
	-c max_connections=20 \\
	-c superuser_reserved_connections=2 \\
	-c shared_buffers=96MB \\
	-c work_mem=4MB \\
	-c maintenance_work_mem=32MB \\
	-c temp_buffers=4MB \\
	-c autovacuum_max_workers=1 \\
	-c max_wal_size=256MB \\
	-c min_wal_size=64MB \\
	-c huge_pages=off \\
	-c synchronous_commit=on \\
	-c fsync=on &
p=$!
trap 'echo "SIGTERM: a fast shutdown"; kill -INT "$p" 2>/dev/null' TERM
while :; do wait "$p"; s=$?; kill -0 "$p" 2>/dev/null || break; done
echo "postgres exited $s"
exit "$s"
`;

export function tasks(server: string) {
  const dbData = volume("tasks-db", { class: "pinned", size: "1Gi" });
  const files = volume("tasks-files", { class: "pinned", size: "1Gi" });

  const database = workload(db, {
    image: images.db,
    user: "70:70",
    command: ["sh", "-c", pg],
    ports: [{ port: 5432 }],
    memory: "384Mi",
    stop_grace: "30s",
    ready_within: "60s",
    env: {
      POSTGRES_USER: "vikunja",
      POSTGRES_DB: "vikunja",
      POSTGRES_PASSWORD_FILE: dbPassword,
    },
    secrets: [{ secret: ref("secret", "tasks-db"), field: "password", path: dbPassword }],
    mounts: [{ volume: dbData, path: "/var/lib/postgresql/data" }],
  });

  const app = workload("tasks", {
    image: server,
    user: "1000:1000",
    ports: [{ port: 3456 }],
    calls: [database],
    memory: "256Mi",
    ready_within: "60s",
    env: {
      VIKUNJA_SERVICE_PUBLICURL: `https://${host}/`,
      VIKUNJA_SERVICE_ENABLEREGISTRATION: "true",
      VIKUNJA_DATABASE_TYPE: "postgres",
      VIKUNJA_DATABASE_HOST: db,
      VIKUNJA_DATABASE_USER: "vikunja",
      VIKUNJA_DATABASE_DATABASE: "vikunja",
      VIKUNJA_DATABASE_PASSWORD_FILE: dbPassword,
      VIKUNJA_DATABASE_MAXOPENCONNECTIONS: "10",
      VIKUNJA_DATABASE_MAXIDLECONNECTIONS: "4",
      VIKUNJA_SERVICE_SECRET_FILE: "/run/secrets/service-secret",
    },
    secrets: [
      { secret: ref("secret", "tasks-db"), field: "password", path: dbPassword },
      { secret: ref("secret", "tasks"), field: "secret", path: "/run/secrets/service-secret" },
    ],
    mounts: [{ volume: files, path: "/app/vikunja/files" }],
  });

  route("tasks", { host, to: app, port: 3456, certificate: "cluster" });
}
