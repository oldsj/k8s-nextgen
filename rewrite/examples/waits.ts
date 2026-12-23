// A reference by name to a workload this file does not declare. It is not refused: it waits,
// unresolved, until a workload of that name exists.
export const front = workload("front", {
  image: "docker.io/library/busybox:1.37",
  calls: [ref("workload", "elsewhere")],
});
