// Layer 1 on ovr-base.ts: a bad port, then a bad memory.
import { web } from "./ovr-base";
override(web, { ports: [{ port: 70001 }] });
override(web, { memory: "1XB" as any });
export { web };
