// A string that doubles is not built until it is read: 31 steps cost nothing inside the time limit,
// and the 2 GiB is built by the tool, outside the engine's interrupt, when the object is declared.
let s = "x"; for (let i = 0; i < 31; i++) s = s + s;
workload("g", { image: "x", env: { A: s } });
