volume("data", { class: "local", size: "1Gi" } as any);
workload("m", { image: "x", mounts: [{ volume: "data", path: "/d" }], secrets: [{ secret: "s", field: "f" }] } as any);
