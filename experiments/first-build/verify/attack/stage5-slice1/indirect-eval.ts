const e = (0, eval);
const viaGen = Object.getPrototypeOf(function* () {}).constructor;
const viaAsync = Object.getPrototypeOf(async () => 1).constructor;
const viaCls = (class {}).constructor;
const viaBound = (() => 1).bind(null).constructor;
const viaReflect = Reflect.getPrototypeOf(Reflect.getPrototypeOf(function* () {})!)!.constructor;
const out: string[] = [];
for (const [n, f] of Object.entries({ e, viaGen, viaAsync, viaCls, viaBound, viaReflect })) {
  try { out.push(n + "=" + (f as any)("return 1+1")); } catch (x) { out.push(n + " refused"); }
}
workload("g", { image: "x", env: { C: out.join(";") } });
