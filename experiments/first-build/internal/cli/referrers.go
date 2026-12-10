package cli

import (
	"encoding/json"
	"flag"
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/api"
)

const ReferrersUsage = "referrers KIND NAME --tenant T | referrers --id ID [--limit N] [--after KEY] [--json]"

// Referrers prints what refers to an object: each object whose dependency reference resolves
// to it, with what that reference does to a delete, then the decisions that belong to it and
// hold its retirement, which are not references (plans/referrers.md).
func Referrers(args []string) int {
	fs := flag.NewFlagSet("referrers", flag.ContinueOnError)
	tenant := fs.String("tenant", "", "the tenant's path, root/... (a bare name is under root)")
	id := fs.String("id", "", "the object's identity; it may be retiring or retired")
	limit := fs.String("limit", "", fmt.Sprintf("referrers on a page, 1 to %d (default %d)", api.ReferrersPageMax, api.ReferrersPage))
	after := fs.String("after", "", "the next page: the key a truncated reply names")
	asJSON := fs.Bool("json", false, "print the reply as JSON")
	cf := connFlags(fs)
	pos, err := Parse(fs, args)
	if err != nil {
		return usageErr("referrers", err.Error())
	}
	if !((*id != "" && len(pos) == 0) || (*id == "" && len(pos) == 2)) {
		return usageErr("referrers", "usage: "+ReferrersUsage)
	}
	// A --limit that was given goes to the route as typed, 0 included, so the command and
	// the route refuse the same values with the route's message.
	var lim *string
	fs.Visit(func(f *flag.Flag) {
		if f.Name == "limit" {
			lim = limit
		}
	})
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	var kind, name string
	if len(pos) == 2 {
		kind, name = pos[0], pos[1]
	}
	rep, err := c.Referrers(cx, TenantPath(*tenant), kind, name, *id, lim, *after)
	if err != nil {
		return fail(err)
	}
	if *asJSON {
		b, _ := json.MarshalIndent(rep, "", "  ")
		fmt.Fprintln(Out, string(b))
		return ExitOK
	}
	PrintReferrers(rep)
	return ExitOK
}

// PrintReferrers prints a referrers reply for a person.
func PrintReferrers(rep api.ReferrersReply) {
	o := rep.Object
	fmt.Fprintf(Out, "read at index %s\n", rep.Index)
	fmt.Fprintf(Out, "%s %s %s in %s (%s)\n", o.Kind, o.Name, o.ID, o.Tenant, o.State)
	switch {
	case rep.Total == 0:
		fmt.Fprintln(Out, "no referrers")
	case rep.Total == 1:
		fmt.Fprintln(Out, "1 referrer")
	default:
		fmt.Fprintf(Out, "%d referrers\n", rep.Total)
	}
	for _, x := range rep.Referrers {
		effect := "refuses a delete"
		if x.Effect == api.EffectWaits {
			effect = "a kept reference; a delete waits for it"
		}
		fmt.Fprintf(Out, "  %s %s %s in %s (%s), through %s: %s\n", x.Kind, x.Name, x.ID, x.Tenant, x.State, x.Through, effect)
	}
	if rep.Withheld > 0 {
		fmt.Fprintf(Out, "  and %d more on this page that this token may not read (in a tenant it may not read, or a secret), counted and not shown\n", rep.Withheld)
	}
	if rep.Truncated {
		if rep.Withheld > 0 {
			fmt.Fprintf(Out, "truncated: this page lists %d and withholds %d of %d referrers; the next page: --after %s\n", len(rep.Referrers), rep.Withheld, rep.Total, rep.Next)
		} else {
			fmt.Fprintf(Out, "truncated: this page shows %d of %d referrers; the next page: --after %s\n", len(rep.Referrers), rep.Total, rep.Next)
		}
		fmt.Fprintln(Out, "each page is its own read, at the index on its first line: a referrer that changes between two pages may be missed or listed twice")
	}
	if len(rep.Decisions) > 0 {
		fmt.Fprintln(Out, "decisions that belong to it and hold it; not references: a delete waits for them and is never refused by them")
		for _, d := range rep.Decisions {
			fmt.Fprintf(Out, "  %s %s %s: %s\n", d.Kind, d.Name, d.ID, d.Why)
		}
	}
	if rep.WithheldDecisions > 0 {
		fmt.Fprintf(Out, "and %d decisions that hold it which this token may not read, counted and not shown\n", rep.WithheldDecisions)
	}
}
