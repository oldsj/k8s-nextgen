// Demonstration step 4: break something five ways, and get a diagnosis for each.
// Apply it in a tenant of its own, then `nextgen view workload NAME` shows why each fails.
// In scripts/stage5.sh a fake node plays each workload's part by its name.

const busybox = "docker.io/library/busybox:1.37";

// Each workload sleeps and is given 1 s to become ready; what differs is written at each call.
const sleeper = (fields: Partial<WorkloadFields>): WorkloadFields => ({
  image: busybox,
  command: ["sleep", "3600"],
  ready_within: "1s",
  ...fields,
});

// 1. An image that does not exist.
export const missing = workload("missing", sleeper({ image: "does-not-exist:1" }));

// 2. A process that exits on start.
export const crash = workload("crash", sleeper({ ports: [{ port: 8080 }] }));

// 3. A declared port the process never listens on: it listens on 9090.
export const listener = workload("listener", sleeper({ ports: [{ port: 8080 }] }));

// 4. Running out of memory: it grows past 64Mi.
export const hog = workload("hog", sleeper({ ports: [{ port: 8080 }], memory: "64Mi" }));

// 5. A dependency that is not ready: shop calls orders, and orders exits on start because it
// is not told where its database is. fixed.ts tells it.
export const orders = workload("orders", sleeper({ ports: [{ port: 8080 }] }));
export const shop = workload("shop", sleeper({ ports: [{ port: 8081 }], calls: [orders] }));
