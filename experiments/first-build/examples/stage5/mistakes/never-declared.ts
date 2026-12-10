// MISTAKE: web calls paymnts, a handle nothing declares.
export const api = workload("api", { image: "docker.io/library/busybox:1.37" });

export const web = workload("web", {
  image: "docker.io/library/busybox:1.37",
  calls: [api, paymnts],
});
