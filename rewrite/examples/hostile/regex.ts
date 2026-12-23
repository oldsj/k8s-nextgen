// EXPECT T0201 4: a regular expression that backtracks for longer than anyone lives.
const re = /^(a+)+$/;
const s = "a".repeat(64) + "!";
export const web = workload("web", { image: String(re.test(s)) });
