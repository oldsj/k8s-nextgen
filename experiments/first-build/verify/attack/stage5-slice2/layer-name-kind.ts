// A layer that tries to rename the object it overrides, or change its kind.
import { web } from "./ovr-base";
override(web, { name: "evil", kind: "volume" } as any);
