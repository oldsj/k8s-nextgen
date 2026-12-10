// About 150 MiB kept, and garbage made beside it: under the run's limit of 256 MiB if the limit
// counts what is kept, over it if it counts what the collector has not yet freed.
const keep: number[][] = [];
for (let i = 0; i < 90; i++) keep.push(Array(100_000).fill(i));
let junk: number[] = [];
for (let i = 0; i < 300; i++) junk = Array(100_000).fill(i);
workload("a", { image: "i" + keep.length + junk.length });
