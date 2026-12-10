// Many strings of 1 MiB, each built in full.
const a: string[] = [];
for (;;) a.push("x".repeat(1 << 20).toUpperCase());
