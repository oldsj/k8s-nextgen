// EXPECT T0201 4: a loop that never ends.
export const web = workload("web", { image: "docker.io/library/busybox:1.37" });
let n = 0;
while (true) n++;
