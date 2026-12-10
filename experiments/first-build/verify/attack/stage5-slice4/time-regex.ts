const hit = /^(a+)+$/.test("a".repeat(64) + "!");
workload("a", { image: "i" + hit });
