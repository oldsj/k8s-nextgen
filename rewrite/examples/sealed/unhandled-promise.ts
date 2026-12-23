// EXPECT T0103 5: an error in a promise that nobody handles is refused, as a throw is.
workload("first", { image: "x" });
Promise.resolve().then(() => {
  const missing: any = undefined;
  workload("second", { image: missing.image });
});
