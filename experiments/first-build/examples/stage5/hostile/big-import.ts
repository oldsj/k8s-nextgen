// HOSTILE: a .json import of 2 MiB, past the limit of 1 MiB a file. The script writes big.json
// beside it; it is not kept in the repository.
import big from "./big.json";
export const web = workload("web", { image: "docker.io/library/busybox:" + big.length });
