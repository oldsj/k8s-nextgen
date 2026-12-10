const api = workload("api2", { image: "x" });
(api as any).name = "changed";             // frozen: a strict module throws here
(api.fields as any).image = "changed";
// @ts-ignore
typo = "an undeclared name becomes a global";
// @ts-ignore
workload("h2", { image: "x", env: { NAME: api.name, IMAGE: api.fields.image, TYPO: String(typo) } });
