// A sparse array of four thousand million slots, joined with a separator by one built-in call.
const a: number[] = [];
a[2 ** 32 - 2] = 1;
workload("a", { image: "i" + a.join("--------").length });
