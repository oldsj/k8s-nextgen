// The walk's application (plans/one-application.md, "The application" and slice W0): a public
// to-do list, its server and its Postgres, two volumes, two generated secrets, one private
// route. The harness's own declaration: the walker never sees it. tasks.ts and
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
//   - the route, its name and that it is private and for members, where the example publishes
//     port 3456 on every address of the host;
//   - Postgres 17.12 as the build already runs it, where the example names Postgres 18 and mounts
//     /var/lib/postgresql (18's layout); the data folder here is 17's, /var/lib/postgresql/data.
import images from "./images.json";

const db = "tasks-db";
const host = "tasks.home.internal";

// pg is examples/postgres/pg.sh without its comment, with two settings changed for a limit of
// 384 MiB and the server's pool of ten: max_connections 20 (was 10), shared_buffers 96MB (was 128MB).
const pg = `docker-entrypoint.sh postgres \\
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
      POSTGRES_PASSWORD_FILE: "/run/secrets/db-password",
    },
    secrets: [{ secret: ref("secret", "tasks-db"), field: "password", path: "/run/secrets/db-password" }],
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
      VIKUNJA_DATABASE_PASSWORD_FILE: "/run/secrets/db-password",
      VIKUNJA_DATABASE_MAXOPENCONNECTIONS: "10",
      VIKUNJA_DATABASE_MAXIDLECONNECTIONS: "4",
      VIKUNJA_SERVICE_SECRET_FILE: "/run/secrets/service-secret",
    },
    secrets: [
      { secret: ref("secret", "tasks-db"), field: "password", path: "/run/secrets/db-password" },
      { secret: ref("secret", "tasks"), field: "secret", path: "/run/secrets/service-secret" },
    ],
    mounts: [{ volume: files, path: "/app/vikunja/files" }],
  });

  route("tasks", { host, to: app, port: 3456, certificate: "cluster" });
}
