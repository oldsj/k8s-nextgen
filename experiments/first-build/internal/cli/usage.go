package cli

import (
	"encoding/json"
	"flag"
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/api"
	"github.com/oldsj/k8s-nextgen/internal/diag"
)

const UsageUsage = "usage --tenant T [--limit N] [--after ID] [--json]"

// Usage prints what a tenant and each tenant below it have been charged for writing to the
// control plane's log: entries and bytes, by share, with the heaviest actors in each
// (plans/write-budgets.md, slice 1), one page of the tree at a time (slice 3); and a tenant's
// memory quota, what it holds and what is left (plans/two-tenants.md, slice G4).
func Usage(args []string) int {
	fs := flag.NewFlagSet("usage", flag.ContinueOnError)
	tenant := fs.String("tenant", "", "the tenant's path, root/... (a bare name is under root)")
	limit := fs.String("limit", "", fmt.Sprintf("tenants a page visits, 1 to %d (default %d)", api.UsagePageMax, api.UsagePage))
	after := fs.String("after", "", "the next page: the identity a truncated reply names")
	asJSON := fs.Bool("json", false, "print the reply as JSON")
	cf := connFlags(fs)
	pos, err := Parse(fs, args)
	if err != nil {
		return usageErr("usage", err.Error())
	}
	if len(pos) != 0 || *tenant == "" {
		return usageErr("usage", "usage: "+UsageUsage)
	}
	// A --limit that was given goes to the route as typed, so the command and the route
	// refuse the same values with the route's message.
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
	rep, err := c.Usage(cx, TenantPath(*tenant), lim, *after)
	if err != nil {
		return fail(err)
	}
	if *asJSON {
		b, _ := json.MarshalIndent(rep, "", "  ")
		fmt.Fprintln(Out, string(b))
		return ExitOK
	}
	PrintUsage(rep)
	return ExitOK
}

// PrintUsage prints a usage reply for a person.
func PrintUsage(rep api.UsageReply) {
	fmt.Fprintf(Out, "usage of %s and the tenants below it, read at index %s\n", rep.Tenant, rep.Index)
	if rep.From.I == 0 {
		fmt.Fprintln(Out, "nothing charged: this store has no usage tables, as it was made before usage was counted")
	} else {
		fmt.Fprintf(Out, "counted from index %s; each entry is charged its size in the log plus %d bytes\n", rep.From, rep.Fixed)
	}
	for _, t := range rep.Tenants {
		fmt.Fprintf(Out, "tenant %s (%s)\n", t.Tenant, t.State)
		if len(t.Shares) == 0 {
			fmt.Fprintln(Out, "  nothing charged")
		}
		if t.Draws != "" {
			fmt.Fprintf(Out, "  draws on the budget of %s\n", t.Draws)
		}
		if m := t.Memory; m != nil {
			held := "its workloads hold " + diag.Bytes(m.Workloads)
			if m.Below > 0 {
				held += " and the quotas of the tenants below it " + diag.Bytes(m.Below)
			}
			fmt.Fprintf(Out, "  memory quota %s: %s; %s left\n", diag.Bytes(m.Quota), held, diag.Bytes(m.Left))
		}
		for _, b := range t.Budgets {
			fmt.Fprintf(Out, "  write budget (%s): %d bytes a minute, %d at most; level now %d bytes", b.Share, b.Rate, b.Capacity, b.Level)
			switch {
			case b.AboveInMS > 0:
				fmt.Fprintf(Out, ", spent: above zero in %d ms of running time", b.AboveInMS)
			case b.AboveInMS < 0:
				fmt.Fprint(Out, ", spent: it refills at nothing")
			}
			fmt.Fprintln(Out)
			if b.Held > 0 {
				fmt.Fprintf(Out, "    its budget is %d bytes a minute; the budgets below it hold %d of it\n", b.Budget, b.Held)
			}
			if b.AllowanceCapacity > 0 || b.Budget > 0 {
				fmt.Fprintf(Out, "    allowance for deletes and child budgets: %d bytes a minute, %d at most; level now %d bytes\n", b.Budget, b.AllowanceCapacity, b.AllowanceLevel)
			}
		}
		for _, s := range t.Shares {
			fmt.Fprintf(Out, "  %s: %d entries, %d bytes\n", s.Share, s.Entries, s.Bytes)
			for _, a := range s.Heaviest {
				fmt.Fprintf(Out, "    %s: %d entries, %d bytes\n", a.Actor, a.Entries, a.Bytes)
			}
			if s.Others > 0 {
				fmt.Fprintf(Out, "    and %d other actors: %d entries, %d bytes\n", s.Others, s.OthersEntries, s.OthersBytes)
			}
		}
	}
	if rep.Truncated {
		fmt.Fprintf(Out, "truncated: this page visited %d tenants; the next page: --after %s\n", rep.Visited, rep.Next)
	}
}
