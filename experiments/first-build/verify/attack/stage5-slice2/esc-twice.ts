// A name with an escape sequence declared twice: the tool's own refusal (T0104).
workload("d\u001b[31mRED", { image: "busybox" });
workload("d\u001b[31mRED", { image: "busybox" });
