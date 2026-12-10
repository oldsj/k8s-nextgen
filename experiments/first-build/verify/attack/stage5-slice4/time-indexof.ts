// indexOf over a sparse array, again and again inside one reduce callback-free built-in.
const a: number[] = [];
a.length = 2 ** 32 - 1;
workload("a", { image: "i" + a.lastIndexOf(7) + a.indexOf(7) + a.includes(7 as never) });
