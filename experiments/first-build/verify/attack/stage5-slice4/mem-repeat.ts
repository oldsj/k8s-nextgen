// One built-in call asked for 2 GiB.
const s = "x".repeat(2 ** 31 - 1);
workload("a", { image: "i" + s.charCodeAt(s.length - 1) });
