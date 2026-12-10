// A getter that loops, read by a built-in call.
const o = { get x(): number { for (;;) {} } };
workload("a", { image: "i" + Object.values(o).length });
