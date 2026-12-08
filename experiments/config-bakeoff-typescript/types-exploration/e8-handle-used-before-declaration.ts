// The same thing written with a handle that is not declared yet.
const image = "registry.example/a@sha256:9b2f1d7c61e0a4f3b8c5d2e6f7a8091b2c3d4e5f60718293a4b5c6d7e8f90a1b";
export const a = workload("a", { image, calls: [b] });
export const b = workload("b", { image, calls: [a] });
