// MISTAKE: "imge" instead of "image".
export const api = workload("api", {
  imge: "docker.io/library/busybox:1.37",
  ports: [{ port: 8080 }],
});
