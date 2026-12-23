// EXPECT T0105 2: a bare name in calls. A reference is a handle, or ref("workload", "api").
export const web = workload("web", {
  image: "docker.io/library/busybox:1.37",
  calls: ["api"],
});
