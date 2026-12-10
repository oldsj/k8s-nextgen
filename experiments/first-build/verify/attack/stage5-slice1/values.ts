workload("vals", {
  image: "x",
  memory: 9007199254740993 as any,          // 2^53 + 1: not a JavaScript number
  ready_within: 1.5 as any,
  stop_grace: 1e21 as any,
  env: { ["__proto__"]: "p", ref: "r", fields: "f", EMPTY: "", "": "emptykey", LONE: "\ud800", NUL: "a\u0000b" } as any,
  ports: [{ port: -0 }],
  user: null as any,
  command: [],
});
