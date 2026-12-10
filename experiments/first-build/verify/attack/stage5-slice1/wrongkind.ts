const v = volume("data", { size: "1Gi" } as any);
workload("b", { image: "x", calls: [v as any] });
