// A layer writes a field whose name holds a dot; the server refuses it as unknown.
import { web } from "./ovr-base";
override(web, { "a.b": 1 } as any);
