// EXPECT T0203 3: a function that calls itself without end.
function down(n: number): number {
  return down(n + 1) + 1;
}
export const web = workload("web", { image: String(down(0)) });
