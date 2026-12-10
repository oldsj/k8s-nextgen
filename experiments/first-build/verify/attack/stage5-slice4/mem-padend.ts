// One padEnd to 1 GiB.
const s = "".padEnd(2 ** 30, "ab");
workload("a", { image: "i" + s.charCodeAt(s.length - 1) });
