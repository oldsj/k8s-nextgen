// NOT A MISTAKE: a reference by name to a workload this file does not declare. The store
// answers for it: the reference waits, unresolved, until a workload of that name exists.
export const web2 = workload("web2", {
  image: "docker.io/library/busybox:1.37",
  calls: [ref("workload", "paymnts")],
});
