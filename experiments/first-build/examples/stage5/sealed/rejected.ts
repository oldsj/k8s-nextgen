// SEALED: an error in a promise nobody handles is refused, as a throw is.
workload("first", { image: "docker.io/library/busybox:1.37" });
Promise.resolve().then(() => {
  const missing: any = undefined;
  workload("second", { image: missing.image });
});
