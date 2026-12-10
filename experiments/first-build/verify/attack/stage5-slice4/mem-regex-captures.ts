// matchAll over 64 MiB, every match with three captures, spread into one array.
const m = [..."abc".repeat(1 << 24).matchAll(/(a)(b)(c)/g)];
workload("a", { image: "i" + m.length });
