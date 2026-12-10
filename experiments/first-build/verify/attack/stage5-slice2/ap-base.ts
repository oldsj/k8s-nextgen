export const api = workload("api", { image: "busybox:base" });
export const web = workload("web", { image: "busybox:base", calls: [api] });
