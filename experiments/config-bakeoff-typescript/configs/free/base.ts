// Base configuration: one secret, two workloads.
// Free style: the same objects as ../plain/base.ts, written as a program.

const REGISTRY = "registry.example";

type ServiceSpec = {
  digest: string;
  replicas?: number;
  memory?: Size;
  secrets?: Record<string, string>; // env name -> key of db-creds
  settings?: Record<string, string>; // env name -> literal value
  calls?: string[]; // names of services declared earlier in the table
};

export const dbCreds = secret("db-creds");

// The table of services. Order matters: a service can only call one above it.
const services: Record<string, ServiceSpec> = {
  ledger: {
    digest: "4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945",
  },
  api: {
    digest: "9b2f1d7c61e0a4f3b8c5d2e6f7a8091b2c3d4e5f60718293a4b5c6d7e8f90a1b",
    replicas: 3,
    memory: "1Gi",
    secrets: { DB_PASSWORD: "password" },
    settings: { LOG_LEVEL: "info" },
    calls: ["ledger"],
  },
};

// The shared "web service" default, as a function.
function webService(name: string, spec: ServiceSpec, declared: Map<string, Workload>): Workload {
  const env: WorkloadFields["env"] = {};
  for (const [variable, key] of Object.entries(spec.secrets ?? {})) {
    env[variable] = dbCreds.key(key);
  }
  for (const [variable, value] of Object.entries(spec.settings ?? {})) {
    env[variable] = value;
  }

  const fields: WorkloadFields = {
    priority: "standard",
    memory: spec.memory ?? "768Mi",
    image: `${REGISTRY}/${name}@sha256:${spec.digest}`,
    calls: (spec.calls ?? []).map((callee) => {
      const target = declared.get(callee);
      if (!target) throw new Error(`${name} calls ${callee}, which is not declared above it`);
      return target;
    }),
  };
  if (spec.replicas !== undefined) fields.replicas = spec.replicas;
  if (Object.keys(env).length > 0) fields.env = env;
  return workload(name, fields);
}

export const workloads = new Map<string, Workload>();
for (const [name, spec] of Object.entries(services)) {
  workloads.set(name, webService(name, spec, workloads));
}
