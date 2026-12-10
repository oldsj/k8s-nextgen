// A value shaped like a handle, never returned by a declaring call.
const fake: any = { ref: { kind: "workload", name: "ghost" } };
workload("a", { image: "x", calls: [fake] });
