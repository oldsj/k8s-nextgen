// EXPECT server 2: a port is from 1 to 65535, which the control plane says.
export const api = workload("api", {
  image: "docker.io/library/busybox:1.37",
  ports: [{ port: 99999 }],
});
