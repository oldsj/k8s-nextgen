// Exponential allocation: an array that doubles on every step.
let a: number[] = [0];
for (;;) a = a.concat(a);
export {};
