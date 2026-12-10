// HOSTILE: a function that calls itself for ever. The engine stops it at its call depth.
function down(n: number): number {
  return down(n + 1) + 1;
}
export const web = workload("web", { image: "docker.io/library/busybox:" + down(0) });
