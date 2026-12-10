// One built-in call: the engine checks its interrupt between instructions of the script, and the comparator is script.
const a: number[] = []; for (let i = 0; i < 3_000_000; i++) a.push((i * 7919) % 1000003);
a.sort((x, y) => x - y);
workload("g", { image: "x" });
