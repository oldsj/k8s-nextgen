// A getter that loops, read by the surface itself when it copies the fields.
workload("a", { get image(): string { for (;;) {} } });
