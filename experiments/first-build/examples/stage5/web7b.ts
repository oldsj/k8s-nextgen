// Demonstration step 7: the workload that replaces web under the same name, after web is
// deleted. A layer on web7.ts: the same workload on an older image.
import { web } from "./web7";

override(web, { image: "docker.io/library/busybox:1.36" });
