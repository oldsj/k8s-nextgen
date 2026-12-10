const script = `
line two of a template
line three ${1 + 1}
`;
workload("after", { image: "x", command: ["sh", "-c", script], imge: 1 } as any);
const text = `a
b`; workload("sameline", { image: "x", imge: 2 } as any);
