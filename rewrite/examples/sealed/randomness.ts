// EXPECT T0103 2: randomness.
export const web = workload("web", { image: "x", env: { SEED: String(Math.random()) } });
