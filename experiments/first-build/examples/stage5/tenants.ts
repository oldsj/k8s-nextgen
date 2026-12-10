// Two more tenants for the demonstration's later steps. Applied in the root, beside tenant.ts.

export const lab = tenant("lab", { description: "where broken.ts breaks five ways" });
export const replay = tenant("replay", { description: "where web7.ts is approved, lost and replaced" });
