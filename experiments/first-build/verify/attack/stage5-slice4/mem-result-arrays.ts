// The result: 400 objects, each with five thousand empty lists.
for (let i = 0; i < 400; i++) workload("a" + i, { image: "x", args: Array(5_000).fill([]) } as any);
