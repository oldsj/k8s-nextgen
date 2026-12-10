// An endless chain of promise jobs, after the script's last line.
workload("before", { image: "x" });
let n = 0;
function again(): void { n++; Promise.resolve().then(again); }
again();
