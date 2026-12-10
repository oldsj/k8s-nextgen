const api = workload("api", { image: "x" });
const p: any = new Proxy(api as any, {});
workload("b", { image: "x", calls: [p] });
