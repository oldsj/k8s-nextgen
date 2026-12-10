// A kind's name of 2 GiB, made by joining: the surface looks it up.
let s = "k";
for (let i = 0; i < 31; i++) s += s;
workload("a", { image: "x", needs: [ref(s as any, "x")] } as any);
