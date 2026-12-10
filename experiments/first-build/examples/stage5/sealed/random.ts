// SEALED: randomness.
export const web = workload("web", {
  image: "docker.io/library/busybox:1.37",
  env: { SEED: String(Math.random()) },
});
