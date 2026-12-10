// JSON.stringify of a sparse array: one built-in call writes "null," four thousand million times.
const a: number[] = [];
a[2 ** 32 - 2] = 1;
workload("a", { image: "i" + JSON.stringify(a).length });
