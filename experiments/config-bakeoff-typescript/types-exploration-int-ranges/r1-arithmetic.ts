// With replicas typed as 1 | 2 | ... | 100, any arithmetic gives back a plain number.
const image = "registry.example/a@sha256:9b2f1d7c61e0a4f3b8c5d2e6f7a8091b2c3d4e5f60718293a4b5c6d7e8f90a1b";
const base = 2;
export const a = workload("a", { image, replicas: 4 });        // fine
export const b = workload("b", { image, replicas: base * 2 }); // number, not 1..100
