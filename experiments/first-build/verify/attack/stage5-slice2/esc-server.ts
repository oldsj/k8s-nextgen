// The server refuses a name holding an escape sequence; its rejection names the object.
workload("ab\u001b[31mRED\u001b]0;title\u0007", { image: "busybox" });
