import { wa } from "./cycle-a";
export const wb = workload("wb", { image: "busybox" });
override(wa, { image: "from-b" });
