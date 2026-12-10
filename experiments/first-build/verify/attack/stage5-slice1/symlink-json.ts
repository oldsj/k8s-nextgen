import c from "./linked.json";
workload("g", { image: "x", env: { C: c.secret } });
