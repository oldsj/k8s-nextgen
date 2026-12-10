// A link named .ts to a file that is not TypeScript, read whole as text.
// @ts-ignore
import t from "./anyfile.ts" with { type: "text" };
workload("g", { image: "x", env: { C: String(t) } });
