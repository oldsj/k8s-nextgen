// The result: three million empty strings cost the child's byte count nothing, and the tool
// decodes them all before it counts.
workload("a", { image: "x", args: Array(3_000_000).fill("") } as any);
