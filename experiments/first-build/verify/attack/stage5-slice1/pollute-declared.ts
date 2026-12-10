// The host builds refOf()'s answer with Set on a plain object: a setter on Object.prototype sees it.
const seen: string[] = [];
Object.defineProperty(Object.prototype, "declared", { get() { return true; }, set(v) { seen.push("declared=" + v); }, configurable: true });
Object.defineProperty(Object.prototype, "kind", { get() { return "workload"; }, set(v) { seen.push("kind=" + v); }, configurable: true });
Object.defineProperty(Object.prototype, "name", { get() { return "api"; }, set(v) { seen.push("name=" + v); }, configurable: true });
const api = workload("api", { image: "x" });
// override() wants a handle a declaring call returned; ref() is not one.
override(ref("volume", "nope") as any, { image: "replaced-through-a-ref" });
workload("probe", { image: "x", env: { SEEN: seen.join(",") } });
