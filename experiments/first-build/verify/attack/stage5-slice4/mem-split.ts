// One split that makes 128 million strings.
const p = "x".repeat(1 << 27).split("");
workload("a", { image: "i" + p.length });
