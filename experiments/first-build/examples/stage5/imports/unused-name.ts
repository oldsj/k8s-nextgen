// NOT A MISTAKE: base is imported and its name is not used. The file it names runs all the
// same, so the changeset holds both base and top.
import { base } from "./base";

export const top = workload("top", { image: "docker.io/library/busybox:1.37" });
