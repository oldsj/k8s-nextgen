const o: any = { get x(): number { return o.x + 1; } };
workload("a", { image: "i" + o.x });
