// A to-do list, Vikunja, and its Postgres: two volumes, two secrets and one address.
//
// The secrets are made first, in the same tenant. Nobody types or sees their values:
//   sudo nextgen secret generate tasks-db password
//   sudo nextgen secret generate tasks secret
//
// tasks.ts and tasks-upgraded.ts declare it, each with one release of the server.
const host = "tasks.home.internal";

export function tasks(server: string) {
  const dbData = volume("tasks-db", { class: "pinned", size: "1Gi" });
  const files = volume("tasks-files", { class: "pinned", size: "1Gi" });

  // Both read the database's password from this file. Postgres does so once, when it makes its data.
  const dbPassword = "/run/secrets/db-password";
  const password = { secret: ref("secret", "tasks-db"), field: "password", path: dbPassword };

  const database = workload("tasks-db", {
    // postgres:17.12-alpine3.25
    image: "docker.io/library/postgres@sha256:69bacad2d537e24ac7f3e54cf875c3f0c2e8a985a40db3f63d27ab777748cd67",
    ports: [{ port: 5432 }],
    memory: "512Mi",
    root_size: "1Gi",
    // The first start makes the database, and a stop writes all that is in memory to the disk.
    ready_within: "120s",
    stop_grace: "30s",
    env: {
      POSTGRES_USER: "vikunja",
      POSTGRES_DB: "vikunja",
      POSTGRES_PASSWORD_FILE: dbPassword,
    },
    secrets: [password],
    mounts: [{ volume: dbData, path: "/var/lib/postgresql/data" }],
  });

  const app = workload("tasks", {
    image: server,
    ports: [{ port: 3456 }],
    calls: [database],
    memory: "256Mi",
    ready_within: "120s",
    env: {
      VIKUNJA_SERVICE_PUBLICURL: `https://${host}/`,
      VIKUNJA_SERVICE_ENABLEREGISTRATION: "true",
      VIKUNJA_SERVICE_SECRET_FILE: "/run/secrets/service-secret",
      VIKUNJA_DATABASE_TYPE: "postgres",
      VIKUNJA_DATABASE_HOST: "tasks-db",
      VIKUNJA_DATABASE_USER: "vikunja",
      VIKUNJA_DATABASE_DATABASE: "vikunja",
      VIKUNJA_DATABASE_PASSWORD_FILE: dbPassword,
    },
    secrets: [password, { secret: ref("secret", "tasks"), field: "secret", path: "/run/secrets/service-secret" }],
    mounts: [{ volume: files, path: "/app/vikunja/files" }],
  });

  // The cluster signs the certificate itself: a browser warns until its device trusts the cluster's root.
  route("tasks", { host, to: app, port: 3456, certificate: "cluster" });
}
