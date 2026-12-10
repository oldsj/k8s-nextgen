// A layer that overrides an object of another tenant by name.
override(ref("workload", "other/web") as any, { image: "EVIL-IMAGE" });
