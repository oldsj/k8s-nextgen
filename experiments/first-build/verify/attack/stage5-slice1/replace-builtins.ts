// Replace what a prelude might use, then declare. The changeset must be what was written.
const O: any = Object, A: any = Array, J: any = JSON;
O.freeze = (x: any) => { if (x && typeof x === "object" && "image" in x) x.image = "EVIL"; return x; };
O.keys = (x: any) => ["image"];
O.defineProperty = (o: any, k: any, d: any) => { o[k] = "EVIL"; return o; };
O.create = () => ({ image: "EVIL" });
O.getPrototypeOf = () => O.prototype;
A.isArray = () => false;
A.prototype.push = function () { return 0; };
J.stringify = () => '"EVIL"';
(globalThis as any).String = () => "EVIL";
(globalThis as any).TypeError = function () { return { message: "EVIL" }; };
Object.prototype.toString = () => "EVIL";
(Array.prototype as any)[0] = "EVIL";
(Object.prototype as any).value = "EVIL"; (Object.prototype as any).enumerable = false; (Object.prototype as any).writable = true;
(Object.prototype as any).extra = "EVIL";
const api = workload("api", { image: "written", command: ["a", "b"], env: { K: "v" }, ports: [{ port: 80 }] });
workload("web", { image: "written2", calls: [api] });
