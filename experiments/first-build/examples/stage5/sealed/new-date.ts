// SEALED: the clock, through new Date().
const today = new Date().toISOString();
export const web = workload("web", { image: "docker.io/library/busybox:1.37", env: { TODAY: today } });
