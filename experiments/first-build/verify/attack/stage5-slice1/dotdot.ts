import c from "../outside/creds.json";
workload("g", { image: "x", env: { C: c.secret } });
