// SEALED: await. A source file runs once, to its end, and waits for nothing: the error after
// the await below would otherwise be lost, and the plan would show first alone.
async function main() {
  workload("first", { image: "docker.io/library/busybox:1.37" });
  await Promise.resolve();
  const missing: any = undefined;
  workload("second", { image: missing.image });
}
main();
