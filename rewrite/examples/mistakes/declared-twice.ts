// EXPECT T0104 4: api is declared again, and base.ts has it already.
import "./base";

export const again = workload("api", { image: "docker.io/library/busybox:1.37" });
