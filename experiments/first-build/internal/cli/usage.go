package cli

import (
	"encoding/json"
	"flag"
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/api"
)

const UsageUsage = "usage --tenant T [--json]"

// Usage prints what a tenant and each tenant below it have been charged for writing to the
// control plane's log: entries and bytes, by share, with the heaviest actors in each
// (plans/write-budgets.md, slice 1).
func Usage(args []string) int {
	fs := flag.NewFlagSet("usage", flag.ContinueOnError)
	tenant := fs.String("tenant", "", "the tenant's path, root/... (a bare name is under root)")
	asJSON := fs.Bool("json", false, "print the reply as JSON")
	cf := connFlags(fs)
	pos, err := Parse(fs, args)
	if err != nil {
		return usageErr("usage", err.Error())
	}
	if len(pos) != 0 || *tenant == "" {
		return usageErr("usage", "usage: "+UsageUsage)
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	rep, err := c.Usage(cx, TenantPath(*tenant))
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
		for _, b := range t.Budgets {
			fmt.Fprintf(Out, "  write budget (%s): %d bytes a minute, %d at most; level now %d bytes", b.Share, b.Rate, b.Capacity, b.Level)
			if b.AboveInMS > 0 {
				fmt.Fprintf(Out, ", spent: above zero in %d ms of running time", b.AboveInMS)
			}
			fmt.Fprintln(Out)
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
}
