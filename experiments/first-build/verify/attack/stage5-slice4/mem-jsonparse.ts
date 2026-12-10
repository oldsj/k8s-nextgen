// JSON.parse of 60 MiB: thirty million numbers from one built-in call.
const v = JSON.parse("[" + "0,".repeat(3e7) + "0]");
workload("a", { image: "i" + v.length });
