// join of a sparse array with an empty separator: four thousand million turns, little memory.
const a: number[] = [];
a[2 ** 32 - 2] = 1;
workload("a", { image: "i" + a.join("").length });
