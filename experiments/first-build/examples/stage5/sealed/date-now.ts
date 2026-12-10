// SEALED: the clock.
export const web = workload("web", {
  image: "docker.io/library/busybox:1.37",
  env: { STARTED: String(Date.now()) },
});
