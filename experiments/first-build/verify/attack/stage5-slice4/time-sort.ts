// sort with a comparator that never agrees with itself and spins.
const a = Array.from({ length: 200_000 }, (_, i) => i);
a.sort((x, y) => { let n = 0; for (let i = 0; i < 1e9; i++) n += i; return n > 0 ? 1 : -1; });
workload("a", { image: "i" + a.length });
