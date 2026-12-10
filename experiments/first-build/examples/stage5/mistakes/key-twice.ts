// MISTAKE: one key written twice in one object.
export const web = workload("web", {
  image: "docker.io/library/busybox:1.37",
  memory: "128Mi",
  memory: "256Mi",
});
