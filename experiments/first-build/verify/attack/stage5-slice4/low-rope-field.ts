// A field of 2 GiB, made by joining, inside a list inside a map.
let s = "v";
for (let i = 0; i < 31; i++) s += s;
workload("a", { image: "x", env: { A: s }, args: [s] } as any);
