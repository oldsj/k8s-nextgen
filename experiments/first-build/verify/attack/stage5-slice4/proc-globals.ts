// Every global the engine exposes, by name, and what kind of thing each is.
const g: any = globalThis;
const names = Object.getOwnPropertyNames(g).sort();
workload("globals", { image: "x", env: Object.fromEntries(names.map((n) => { let t = "?"; try { t = typeof g[n]; } catch (e) { t = "throws"; } return [n, t]; })) } as any);
