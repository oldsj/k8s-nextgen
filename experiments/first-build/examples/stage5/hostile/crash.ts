// HOSTILE: an array nested 200,000 deep, flattened by one built-in call. The engine recurses in
// Go once for each level, past the evaluating process's stack, and that process crashes. The
// tool reports that it ended without a result.
let v: any = [1];
for (let i = 0; i < 200_000; i++) v = [v];
export const web = workload("web", { image: "docker.io/library/busybox:" + v.flat(Infinity).length });
