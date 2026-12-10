// MISTAKE: a syntax error, the comma missing between two fields.
export const web = workload("web", {
  image: "docker.io/library/busybox:1.37"
  memory: "128Mi",
});
