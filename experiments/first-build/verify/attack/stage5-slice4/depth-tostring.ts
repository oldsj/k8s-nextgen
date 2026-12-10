const o: any = { toString() { return "" + o; } };
workload("a", { image: "i" + o });
