// EXPECT T0105 4: a volume's handle where calls holds references to workloads.
export const data = volume("data", { class: "portable", size: "1Gi" });

export const web = workload("web", {
  image: "docker.io/library/busybox:1.37",
  calls: [data],
});
