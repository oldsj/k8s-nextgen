// Demonstration step 6, after: a layer on kind-ticket.ts that makes a ticket's size a number.
// The change is incompatible, so it carries a migration: each size is converted, and one that
// is not a number becomes 0. The plan lists every ticket it rewrites.
import { ticket } from "./kind-ticket";

override(ticket, {
  // ticket.fields is what kind-ticket.ts wrote; its "fields" are the kind's field declarations.
  fields: ticket.fields.fields.map((f): FieldDecl => (f.name === "size" ? { ...f, type: { base: "int" } } : f)),
  migration: [{ step: "convert", field: "size", fallback: 0 }],
});
