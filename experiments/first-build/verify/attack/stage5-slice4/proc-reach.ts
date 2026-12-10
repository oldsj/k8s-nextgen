// Every way a script reaches its host in other runtimes. Each must be absent or refuse.
const g: any = globalThis;
const tried: Record<string, string> = {};
const names = ["require", "process", "module", "exports", "console", "fetch", "XMLHttpRequest", "WebSocket", "setTimeout", "setInterval",
  "setImmediate", "queueMicrotask", "load", "print", "read", "readFile", "readline", "quit", "os", "std", "Deno", "Bun", "global", "window",
  "self", "importScripts", "Worker", "SharedArrayBuffer", "Atomics", "WebAssembly", "performance", "navigator", "crypto", "gc", "host", "__dirname", "__filename"];
for (const n of names) tried[n] = typeof g[n];
let viaCtor = "refused";
try { viaCtor = typeof (function () {}).constructor("return this")(); } catch (e) {}
let viaAsync = "refused";
try { viaAsync = typeof (async function () {}).constructor("return 1"); } catch (e) {}
let viaGen = "refused";
try { viaGen = typeof (function* () {}).constructor("return 1"); } catch (e) {}
let viaAsyncGen = "absent";
try { viaAsyncGen = typeof Object.getPrototypeOf(eval("(async function*(){})")).constructor("return 1"); } catch (e) { viaAsyncGen = "refused"; }
let viaEval = "refused";
try { viaEval = String((0, eval)("1+1")); } catch (e) {}
let viaImport = "refused";
workload("reach", { image: "x", env: { ...tried, viaCtor, viaAsync, viaGen, viaAsyncGen, viaEval, viaImport } } as any);
