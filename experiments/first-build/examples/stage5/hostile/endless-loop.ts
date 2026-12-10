// HOSTILE: a loop that never ends. The engine stops it at the run's time limit, at the loop.
export const web = workload("web", { image: "docker.io/library/busybox:1.37" });
let n = 0;
while (true) {
  n++;
}
