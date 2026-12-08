// MISTAKE 5, the TypeScript way: api says replicas 3, then spreads a second
// shared default that says replicas 5. The later one wins.
// Base configuration: one secret, two workloads.
// Plain style: constants, objects and calls. No loops, no branches, no functions.

// The shared "web service" default. A workload that spreads it gets these
// values unless it writes its own after the spread.
const webService = {
  priority: "standard",
  memory: "768Mi",
} satisfies Partial<WorkloadFields>;

const highAvailability = {
  replicas: 5,
} satisfies Partial<WorkloadFields>;

export const dbCreds = secret("db-creds");

export const ledger = workload("ledger", {
  ...webService,
  image: "registry.example/ledger@sha256:4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945",
});

export const api = workload("api", {
  ...webService,
  image: "registry.example/api@sha256:9b2f1d7c61e0a4f3b8c5d2e6f7a8091b2c3d4e5f60718293a4b5c6d7e8f90a1b",
  replicas: 3,
  memory: "1Gi",
  env: {
    DB_PASSWORD: dbCreds.key("password"),
    LOG_LEVEL: "info",
  },
  calls: [ledger],
  ...highAvailability,
});
