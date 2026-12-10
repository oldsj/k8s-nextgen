// Two layers that import each other.
import { wb } from "./cycle-b";
export const wa = workload("wa", { image: "busybox" });
override(wb, { image: "from-a" });
