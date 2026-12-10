import c from "./linkdir/creds.json";
workload("g", { image: "x", env: { C: c.secret } });
