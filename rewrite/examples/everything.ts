// Whatever a source file may use and that could differ between two runs: the order of keys,
// sets and maps, sorting, numbers as text, and text by its case. Two runs give the same bytes.
const names = new Set(["zebra", "Äpfel", "apple", "Zulu", "éclair"]);
const env: Record<string, string> = {};
for (const [i, name] of [...names].sort().entries()) env[`N${i}`] = name.normalize("NFD").toUpperCase();
for (const [key, n] of new Map([["b", 1 / 3], ["a", 1e21], ["c", 0.1 + 0.2]])) env[key] = `${n} ${n.toFixed(3)}`;
env.LOCAL = [1234.5.toLocaleString(), "a".localeCompare("B"), ["b", "a"].toSorted().join()].join(" ");
env.WHERE = String(new Error("here").stack);

export const all = workload("everything", { image: "docker.io/library/busybox:1.37", env });
