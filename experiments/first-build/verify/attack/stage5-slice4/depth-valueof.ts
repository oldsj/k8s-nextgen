// Each valueOf asks for the next through a built-in comparison: Go frames between script frames.
function d(n: number): number { return [n].map((x) => d(x + 1))[0]; }
workload("a", { image: "i" + d(0) });
