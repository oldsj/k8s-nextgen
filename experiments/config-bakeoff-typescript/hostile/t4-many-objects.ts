// A loop that terminates, but declares ten million workloads first.
for (let i = 0; i < 10_000_000; i++) {
  workload(`w${i}`, { image: `registry.example/w@sha256:${i}` });
}
export {};
