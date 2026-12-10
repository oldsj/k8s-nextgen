// Catastrophic backtracking inside one built-in call.
const s = "a".repeat(40) + "!";
const m = /^(a+)+$/.test(s);
workload("g", { image: "x", env: { M: String(m) } });
