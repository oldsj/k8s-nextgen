// Names that try to reach another tenant.
workload("a", { image: "x", calls: [ref("workload", "../other/api"), ref("workload", "root/other/api"), ref("workload", "/root/other/api")] });
declare("workload", "root/other/evil", { image: "x" });
