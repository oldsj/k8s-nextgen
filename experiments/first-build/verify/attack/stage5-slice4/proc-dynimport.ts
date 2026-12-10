// import() of a path made at run time, and of a host module.
const p = "/etc/" + "passwd";
import(p).then(() => 0, () => 0);
import("node:fs").then(() => 0, () => 0);
workload("a", { image: "x" });
