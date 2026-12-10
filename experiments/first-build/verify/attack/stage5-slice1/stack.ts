function f() { return String(new Error("e").stack); }
workload("g", { image: "x", env: { STACK: f() } });
