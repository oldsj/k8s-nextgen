// One replace that turns 128 MiB into 2 GiB.
const s = "x".repeat(1 << 27).replace(/x/g, "yyyyyyyyyyyyyyyy");
workload("a", { image: "i" + s.length });
