// JSON.stringify of an object nested 200,000 deep: the engine recurses in Go.
let o: any = {};
for (let i = 0; i < 200_000; i++) o = { a: o };
workload("a", { image: "i" + JSON.stringify(o).length });
