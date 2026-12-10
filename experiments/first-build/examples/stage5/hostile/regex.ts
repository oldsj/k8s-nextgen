// HOSTILE: a regular expression that backtracks for ever. The engine cannot interrupt it: the
// tool's deadline, or the cgroup's kill, ends the evaluating process.
const re = /^(a+)+$/;
const s = "a".repeat(64) + "!";
export const web = workload("web", { image: "docker.io/library/busybox:" + re.test(s) });
