// A volume's handle given a workload's field.
const v = volume("v2", { class: "pinned", size: "1Gi" });
override(v, { image: "x" });
