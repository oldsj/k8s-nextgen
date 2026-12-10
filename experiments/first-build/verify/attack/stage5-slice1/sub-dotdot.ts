import c from "./sub/../../outside/creds.json";
workload("g", { image: "x", env: { C: c.secret } });
