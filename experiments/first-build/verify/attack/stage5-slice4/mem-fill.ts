// One built-in call that fills a hundred million slots.
const a = Array(1e8).fill(0);
workload("a", { image: "i" + a.length });
