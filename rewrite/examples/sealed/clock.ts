// EXPECT T0103 2: the clock.
export const web = workload("web", { image: "x", env: { STARTED: String(Date.now()) } });
