// The shared default written the obvious way, with no annotation.
const webService = {
  priority: "standard",
  memory: "768Mi",
};
export const a = workload("a", {
  ...webService,
  image: "registry.example/a@sha256:9b2f1d7c61e0a4f3b8c5d2e6f7a8091b2c3d4e5f60718293a4b5c6d7e8f90a1b",
});
