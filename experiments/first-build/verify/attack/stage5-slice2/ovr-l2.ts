// Layer 2 on ovr-l1.ts: the port written twice more; the last write (70003, line 4) is the one sent.
import { web } from "./ovr-l1";
override(web, { ports: [{ port: 70002 }] });
override(web, { ports: [{ port: 70003 }] });
override(web, { env: { A: "b" } });
