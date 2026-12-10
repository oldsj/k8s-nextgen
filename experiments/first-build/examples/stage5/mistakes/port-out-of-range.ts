// MISTAKE: a port of 99999. The server refuses it: a port is from 1 to 65535.
export const api = workload("api", {
  image: "docker.io/library/busybox:1.37",
  ports: [{ port: 99999 }],
});
