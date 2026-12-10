package cli

import (
	"encoding/json"
	"flag"
	"fmt"
	"net/url"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/view"
)

const explainUsage = "usage: explain --changeset C | --request R [--actor A] | --id ID | KIND NAME --tenant T [--json] [--field F]"

// Explain prints what happened to a change: the changeset, then one story per target.
func Explain(args []string) int {
	fs := flag.NewFlagSet("explain", flag.ContinueOnError)
	cs := fs.String("changeset", "", "the changeset's identity")
	req := fs.String("request", "", "a request ID; explains the changeset it committed")
	actor := fs.String("actor", "", "the request's actor (default: yours)")
	id := fs.String("id", "", "an object's identity")
	tenant := fs.String("tenant", "", "the tenant, with KIND NAME")
	asJSON := fs.Bool("json", false, "print the explanation as JSON")
	field := fs.String("field", "", "print one value alone: outcome, name_now, state (of the first target)")
	cf := connFlags(fs)
	pos, err := Parse(fs, args)
	if err != nil {
		return usageErr("explain", explainUsage)
	}
	q := url.Values{}
	switch {
	case *cs != "" && len(pos) == 0:
		q.Set("changeset", *cs)
	case *req != "" && len(pos) == 0:
		q.Set("request", *req)
		if *actor != "" {
			q.Set("actor", *actor)
		}
	case *id != "" && len(pos) == 0:
		q.Set("id", *id)
	case len(pos) == 2 && *tenant != "":
		q.Set("kind", pos[0])
		q.Set("name", pos[1])
		q.Set("tenant", TenantPath(*tenant))
	default:
		return usageErr("explain", explainUsage)
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	ex, err := c.Explain(cx, q)
	if err != nil {
		return fail(err)
	}
	if *asJSON {
		b, _ := json.MarshalIndent(ex, "", "  ")
		fmt.Fprintln(Out, string(b))
		return ExitOK
	}
	if *field != "" {
		if len(ex.Targets) == 0 {
			fmt.Fprintln(Out)
			return ExitOK
		}
		t := ex.Targets[0]
		switch *field {
		case "outcome":
			fmt.Fprintln(Out, t.Outcome)
		case "name_now":
			fmt.Fprintln(Out, t.NameNow)
		case "state":
			fmt.Fprintln(Out, t.Object.State)
		default:
			return usageErr("explain", fmt.Sprintf("no field %q", *field))
		}
		return ExitOK
	}
	printExplanation(ex)
	return ExitOK
}

func printExplanation(ex view.Explanation) {
	if c := ex.Changeset; c != nil {
		var by []string
		by = append(by, "by "+c.Writer)
		if c.Agent != "" {
			by = append(by, "agent "+c.Agent)
		}
		if c.RequestID != "" {
			by = append(by, "request "+c.RequestID)
		}
		if c.Approval != "" {
			by = append(by, "approval "+c.Approval)
		}
		fmt.Fprintf(Out, "changeset %s in %s at index %s, %d changes, %s\n", c.ID, c.Tenant, c.Index, c.Changes, strings.Join(by, ", "))
	} else {
		fmt.Fprintln(Out, ex.Subject)
	}
	for _, t := range ex.Targets {
		line := fmt.Sprintf("  %s %s %s: %s", t.Object.Kind, t.Object.Name, t.Object.ID, t.Object.State)
		if t.NameNow != "" {
			line += "; the name is now " + t.NameNow
		}
		fmt.Fprintln(Out, line)
		for _, h := range t.HeldBy {
			fmt.Fprintf(Out, "    held by: %s\n", h)
		}
		if t.Applied != "" {
			fmt.Fprintf(Out, "    applied: %s\n", t.Applied)
		}
		if t.Outcome != "" {
			fmt.Fprintf(Out, "    outcome: %s\n", t.Outcome)
		}
		for _, d := range t.Decisions {
			fmt.Fprintf(Out, "    decision %s\n", d)
		}
		for _, r := range t.Ran {
			fmt.Fprintf(Out, "    ran: %s\n", r)
		}
		for i, d := range t.Diagnosis {
			fmt.Fprintf(Out, "    diagnosis: %s\n", d)
			if i < len(t.Declared) {
				if l := declaredLine(t.Declared[i], t.Object.Kind, t.Object.Name); l != "" {
					fmt.Fprintf(Out, "      %s\n", l)
				}
			}
		}
		for _, m := range t.Missing {
			fmt.Fprintf(Out, "    missing: %s\n", m)
		}
		printControllers(t.Controllers)
	}
}

// printControllers prints explain's controllers section: why each controller that acts on
// the object has or has not acted. Every line says where it comes from: the store, the
// controller's function evaluated now and not applied, or this run's memory.
func printControllers(c *view.ControllerSection) {
	if c == nil {
		return
	}
	if c.Error != "" {
		fmt.Fprintf(Out, "    controllers: this section could not be computed, so it does not say why each controller has or has not acted. The lines above were read before it and stand.\n")
		fmt.Fprintf(Out, "      the error: %s\n", c.Error)
		return
	}
	fmt.Fprintf(Out, "    controllers, in the order they run for this object. Read point: index %s, commit time %s; the running clock read %d ms.\n",
		c.ReadIndex, c.ReadTime, c.RunningMs)
	fmt.Fprintf(Out, "      %s\n", c.Summary)
	for _, l := range c.Runtime {
		fmt.Fprintf(Out, "      this run's memory: %s\n", l)
	}
	for _, a := range c.Controllers {
		fmt.Fprintf(Out, "      %s\n", a.Controller)
		if a.Last == nil {
			fmt.Fprintf(Out, "        from the store: it has made no decision about this object\n")
		} else {
			d := *a.Last
			d.Controller = "its last decision"
			fmt.Fprintf(Out, "        from the store: %s\n", d)
			if a.LastCause != "" {
				fmt.Fprintf(Out, "          cause: %s\n", a.LastCause)
			}
		}
		for _, l := range a.Now {
			fmt.Fprintf(Out, "        evaluated now, not applied: %s\n", l)
		}
		for _, l := range a.Memory {
			fmt.Fprintf(Out, "        this run's memory: %s\n", l)
		}
	}
}
