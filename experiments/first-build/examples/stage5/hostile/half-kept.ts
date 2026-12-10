// Not hostile: a file that keeps about half the run's memory limit and makes garbage beside it.
// It must plan. The run's limit is measured after a collection, so garbage the collector has
// not freed yet does not stop it.
const keep: number[][] = [];
for (let i = 0; i < 45; i++) keep.push(Array(100_000).fill(i));
let junk: number[] = [];
for (let i = 0; i < 40; i++) junk = Array(100_000).fill(i);
workload("half", { image: "i" + keep.length + junk.length });
