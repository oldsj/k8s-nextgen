// The stage 1 demonstration's two workloads: web calls api.
// Plain style: constants, objects and calls.

const busybox = "docker.io/library/busybox:1.37";

// serve returns the command that serves one page on a port.
const serve = (page: string, port: number) => [
  "sh",
  "-c",
  `mkdir -p /www && echo ${page} > /www/index.html && exec httpd -f -p ${port} -h /www`,
];

export const api = workload("api", {
  image: busybox,
  command: serve("api", 8080),
  ports: [{ port: 8080 }],
});

export const web = workload("web", {
  image: busybox,
  command: serve("web", 8081),
  ports: [{ port: 8081 }],
  calls: [api],
  memory: "128Mi",
  env: { LOG_LEVEL: "info" },
});
