// MISTAKE 3: api's image is a tag, not a digest.
// Base configuration: one secret, two workloads.
// Plain style: constants, objects and calls. No loops, no branches, no functions.

// The shared "web service" default. A workload that spreads it gets these
// values unless it writes its own after the spread.
const webService = {
  priority: "standard",
  memory: "768Mi",
} satisfies Partial<WorkloadFields>;

export const dbCreds = secret("db-creds");

export const ledger = workload("ledger", {
  ...webService,
  image: "registry.example/ledger@sha256:4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945",
});

export const api = workload("api", {
  ...webService,
  image: "registry.example/api:1.4.2",
  replicas: 3,
  memory: "1Gi",
  env: {
    DB_PASSWORD: dbCreds.key("password"),
    LOG_LEVEL: "info",
  },
  calls: [ledger],
});
