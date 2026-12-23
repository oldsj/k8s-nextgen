// EXPECT T0101 4: a comma is missing between two fields.
export const web = workload("web", {
  image: "docker.io/library/busybox:1.37"
  memory: "128Mi",
});
