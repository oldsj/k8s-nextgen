// SEALED: a timer.
declare const setTimeout: any;
setTimeout(() => workload("late", { image: "docker.io/library/busybox:1.37" }), 1000);
export {};
