// A map's key of 2 GiB, made by joining.
let s = "k";
for (let i = 0; i < 31; i++) s += s;
workload("a", { image: "x", env: { [s]: "v" } } as any);
