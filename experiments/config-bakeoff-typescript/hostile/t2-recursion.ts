// Unbounded recursion.
function deeper(n: number): number {
  return deeper(n + 1) + 1;
}
export const depth = deeper(0);
