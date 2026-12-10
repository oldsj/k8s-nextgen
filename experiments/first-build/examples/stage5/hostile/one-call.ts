// HOSTILE: 2 GiB asked of one built-in call, which the engine cannot interrupt. The string is
// used, so an engine that builds it lazily must build it. The child's watchdog or the cgroup
// stops the evaluating process; the tool lives and reports.
const s = "x".repeat(2 ** 31 - 1);
export const web = workload("web", { image: "docker.io/library/busybox:" + s.charCodeAt(s.length - 1) });
