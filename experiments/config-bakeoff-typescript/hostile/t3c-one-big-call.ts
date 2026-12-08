// A huge allocation inside ONE built-in call: 2 GiB of characters, then 4 GiB.
// The engine cannot be interrupted while a built-in is running.
export const big = "x".repeat(2 ** 31 - 1);
export const bigger = big + big;
