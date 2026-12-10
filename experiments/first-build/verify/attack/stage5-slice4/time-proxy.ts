// A Proxy trap that loops, reached through JSON.stringify.
const p = new Proxy({ a: 1 }, { get() { for (;;) {} } });
workload("a", { image: "i" + JSON.stringify(p) });
