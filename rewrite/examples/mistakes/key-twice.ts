// EXPECT T0101 5: one key written twice in one object. The last would win, and nobody be told.
export const web = workload("web", {
  image: "docker.io/library/busybox:1.37",
  memory: "512Mi",
  memory: "128Mi",
});
