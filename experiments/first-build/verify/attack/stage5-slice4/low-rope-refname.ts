// A reference's name of 2 GiB, made by joining.
let s = "n";
for (let i = 0; i < 31; i++) s += s;
workload("a", { image: "x", needs: [ref("workload", s)] } as any);
