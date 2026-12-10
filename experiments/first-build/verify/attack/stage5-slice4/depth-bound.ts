// A bound function bound to itself 200,000 times: one call unwinds through the engine in Go.
let f: any = function () { return 1; };
for (let i = 0; i < 200_000; i++) f = f.bind(null);
workload("a", { image: "i" + f() });
