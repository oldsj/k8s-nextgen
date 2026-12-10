// SEALED: the environment.
declare const process: any;
export const web = workload("web", {
  image: "docker.io/library/busybox:1.37",
  env: { HOME: process.env.HOME },
});
