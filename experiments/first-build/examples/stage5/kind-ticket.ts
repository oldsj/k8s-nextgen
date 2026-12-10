// Demonstration step 6, before: a ticket belongs to a team, and its size is written as text.
// It imports kind-team.ts, so this file declares both kinds; team is unchanged when this is
// applied after kind-team.ts.
import "./kind-team";

export const ticket = kind("ticket", {
  class: "declared",
  fields: [
    { name: "size", type: { base: "string", max_len: 16 }, required: true, effect: "live" },
    { name: "team", type: { base: "ref", ref: "team" }, required: true, effect: "live" },
  ],
});
