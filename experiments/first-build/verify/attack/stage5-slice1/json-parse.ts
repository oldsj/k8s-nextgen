const api = workload("api", { image: "x" });
const copy: any = JSON.parse(JSON.stringify(api));
workload("b", { image: "x", calls: [copy] });
