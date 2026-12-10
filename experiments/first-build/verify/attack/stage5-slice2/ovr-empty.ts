// An object whose name the server refuses, and a field named "" written by an override.
const w = workload("Bad_Name", { image: "busybox" });
override(w, { "": "x" } as any);
