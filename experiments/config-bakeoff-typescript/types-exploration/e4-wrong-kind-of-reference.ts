// Typed handles: a Secret where a Workload is expected, and the reverse.
const image = "registry.example/a@sha256:9b2f1d7c61e0a4f3b8c5d2e6f7a8091b2c3d4e5f60718293a4b5c6d7e8f90a1b";
const creds = secret("db-creds");
const ledger = workload("ledger", { image });
export const a = workload("a", { image, calls: [creds] });               // a Secret is not a Workload
export const b = workload("b", { image, env: { PASSWORD: creds } });     // a whole Secret, not one key of it
export const c = workload("c", { image, env: { PEER: ledger } });        // a Workload is not a Secret key
export const d = workload("d", { image, calls: [creds.key("password")] }); // a key of a Secret is not a Workload
