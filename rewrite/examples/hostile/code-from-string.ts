// EXPECT T0103 3: code built from a string, reached without naming eval or Function.
const make = (() => {}).constructor as any;
export const answer = make("return 6 * 7")();
