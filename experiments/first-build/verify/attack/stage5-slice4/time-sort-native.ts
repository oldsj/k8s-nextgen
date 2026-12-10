// sort with no comparator: one built-in call compares fifty million strings.
const a = Array(5e7).fill("b");
a.sort();
workload("a", { image: "i" + a.length });
