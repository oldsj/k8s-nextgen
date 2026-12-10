const p: any = new Proxy({}, { get(t, k, r) { return r[k]; } });
workload("a", { image: "i" + p.x });
