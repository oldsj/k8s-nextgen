export const api = workload("api", { image: "busybox", ports: [{ port: 8080 }] });
export const web = workload("web", { image: "busybox", ports: [{ port: 8081 }], calls: [api] });
