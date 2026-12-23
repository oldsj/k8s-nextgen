// EXPECT T0103 3: the environment.
declare const process: any;
export const web = workload("web", { image: "x", env: { HOME: process.env.HOME } });
