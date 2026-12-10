// Demonstration step 6 starts with two kinds the tenant declares for itself. This is the
// first: a team. It is applied on its own, because the store finds the kind a field refers
// to only among kinds already committed; ticket (kind-ticket.ts) cannot come in the same changeset.

export const team = kind("team", {
  class: "declared",
  fields: [{ name: "lead", type: { base: "string", max_len: 64 }, default: "", effect: "live" }],
});
