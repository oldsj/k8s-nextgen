// HOSTILE: ten million objects. The child stops at the objects a changeset may hold, or at the
// memory limit, whichever comes first.
for (let i = 0; i < 10_000_000; i++) {
  workload("w" + i, { image: "docker.io/library/busybox:1.37" });
}
