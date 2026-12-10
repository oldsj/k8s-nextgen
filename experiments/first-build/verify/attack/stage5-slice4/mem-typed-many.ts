// Typed arrays of 8 MiB, for ever.
const a: Float64Array[] = [];
for (;;) a.push(new Float64Array(1 << 20));
