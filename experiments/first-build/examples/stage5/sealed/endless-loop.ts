// SEALED: a loop that never ends. The engine stops it at its time limit.
export const web = workload("web", { image: "docker.io/library/busybox:1.37" });
while (true) {}
