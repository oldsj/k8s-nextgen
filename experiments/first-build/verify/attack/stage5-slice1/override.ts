const o = workload("ov", { image: "x" });

override(o, { ports: [{ port: 99999 }] });
