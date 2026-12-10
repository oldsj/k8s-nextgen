// new Array(n).join: one built-in, time and memory with no interrupt check.
const s = new Array(1 << 28).join("abcdefgh");
workload("g", { image: "x", env: { L: String(s.length) } });
