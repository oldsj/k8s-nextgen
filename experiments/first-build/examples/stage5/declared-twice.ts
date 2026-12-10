// MISTAKE: api is declared again, in a file that imports demo.ts.
// It sits beside demo.ts because a source file imports only files in its own folder.
import "./demo";

export const again =
  workload("api", {
    image: "docker.io/library/busybox:1.37",
  });
