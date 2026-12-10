// One typed array of 2 GiB.
const t = new Uint8Array(2 ** 31 - 1);
workload("a", { image: "i" + t[t.length - 1] });
