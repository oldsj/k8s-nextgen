// The size type is `${number}${unit}`.
const image = "registry.example/a@sha256:9b2f1d7c61e0a4f3b8c5d2e6f7a8091b2c3d4e5f60718293a4b5c6d7e8f90a1b";
export const a = workload("a", { image, memory: "1GB" });   // wrong unit
export const b = workload("b", { image, memory: "1024" });  // no unit
export const c = workload("c", { image, memory: "1.5Gi" }); // not a whole number: the type allows it
export const d = workload("d", { image, memory: "32Mi" });  // below the minimum: the type cannot say "at least 64Mi"
