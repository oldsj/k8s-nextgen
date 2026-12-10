// override() of a ref(): the tool refuses it; the type checker must too.
override(ref("workload", "api"), { image: "x" });
