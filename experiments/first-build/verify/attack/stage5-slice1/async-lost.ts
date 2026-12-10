// A throw after an await is lost: the plan shows half the file and exits 0.
async function main() {
  workload("first", { image: "x" });
  await Promise.resolve();
  const missing: any = undefined;
  workload("second", { image: missing.image });   // TypeError here
  workload("third", { image: "x" });
}
main();
