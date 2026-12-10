function t(s: TemplateStringsArray): string { return t`a`; }
workload("a", { image: t`a` });
