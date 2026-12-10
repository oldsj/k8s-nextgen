// A volume named like the workload the layer overrides; the layer's memory is bad.
import { web } from "./ovr-base";
volume("web", { class: "pinned", size: "1Gi" });
override(web, { memory: "3XB" as any });
