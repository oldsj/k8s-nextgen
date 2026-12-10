// 1,000 workloads with a 7 MiB env between them: what reaches the server.
const big = "x".repeat(7 * 1024);
for (let i = 0; i < 1001; i++) workload("w" + i, { image: "x", env: { A: big } });
