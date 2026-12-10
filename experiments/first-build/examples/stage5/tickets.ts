// Teams and tickets, of the kinds kind-team.ts and kind-ticket.ts declare. Run `nextgen types`
// after they are applied, and an editor knows team() and ticket().

export const platform = team("platform", { lead: "ann" });
export const payments = team("payments", { lead: "bo" });

ticket("login-page", { size: "3", team: platform });
ticket("refunds", { size: "5", team: payments });
ticket("rewrite-billing", { size: "XL", team: payments });
