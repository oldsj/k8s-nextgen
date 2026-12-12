package cli

import (
	"flag"
	"fmt"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/controllers"
)

// What-if (plans/what-if.md, W1): what the controllers would decide at once if a node were
// silent or rebooted.

const WhatIfUsage = "what-if node NAME silent|rebooted [--json]"

// WhatIf asks the control plane what controller:instances, controller:diagnoses and
// controller:outcomes would decide at once under a hypothesis about a node, and prints the
// answer: a verdict for each instance on the node, the diagnoses that would open or end, each
// progressing outcome, the facts the store records about the node, and the limits. The form is
// checked by the server, which says what may be asked.
func WhatIf(args []string) int {
	fs := flag.NewFlagSet("what-if", flag.ContinueOnError)
	asJSON := fs.Bool("json", false, "print the answer as JSON")
	cf := connFlags(fs)
	pos, err := Parse(fs, args)
	if err != nil {
		return usageErr("what-if", WhatIfUsage)
	}
	if len(pos) != 3 || pos[0] != "node" {
		return usageErr("what-if", WhatIfUsage+": a what-if is asked about a node, as `what-if node NAME silent` or `what-if node NAME rebooted`")
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	a, err := c.WhatIf(cx, pos[1], pos[2])
	if err != nil {
		return fail(err)
	}
	if *asJSON {
		return printJSON(a)
	}
	printWhatIf(a)
	return ExitOK
}

func printWhatIf(a controllers.WhatIfAnswer) {
	fmt.Fprintf(Out, "what-if node %s %s: read at index %s, running clock %d ms; one evaluation, not applied\n", a.Node, a.Form, a.ReadIndex, a.RunningMs)
	fmt.Fprintln(Out, "instances (controller:instances):")
	if len(a.Instances) == 0 {
		fmt.Fprintln(Out, "  none on the node, and no workload without an instance")
	}
	for _, i := range a.Instances {
		who := i.Tenant + "/" + i.Workload
		if i.Instance != "" {
			who = i.Instance + " of " + who
		}
		changed := "unchanged"
		if i.Changed {
			changed = "changed"
		}
		failures := fmt.Sprintf("failures %d (unchanged)", i.Failures)
		if i.Failures != i.FailuresBefore {
			failures = fmt.Sprintf("failures %d (was %d)", i.Failures, i.FailuresBefore)
		}
		switch i.Verb {
		case "restarts":
			fmt.Fprintf(Out, "  %-9s %s: generation %d to %d on node %s, reason %s, %s, last end %s\n", i.Verb, who, i.From, i.To, i.Node, i.Reason, failures, orNone(i.LastEnd))
		case "placed":
			fmt.Fprintf(Out, "  %-9s %s: on node %s, reason %s\n", i.Verb, who, i.Node, orNone(i.Reason))
		case "waits":
			if i.WaitsFor != "" {
				fmt.Fprintf(Out, "  %-9s %s: for node %s, pinned volume %s; %s\n", i.Verb, who, i.WaitsFor, orNone(i.Volume), i.Why)
			} else {
				fmt.Fprintf(Out, "  %-9s %s: for a node with a session, no pinned volume fixing it; %s\n", i.Verb, who, i.Why)
			}
		case "stays":
			fmt.Fprintf(Out, "  %-9s %s: %s on node %s, generation %d, %s (%s): %s\n", i.Verb, who, orNone(i.State), orNone(i.Node), i.From, failures, changed, i.Why)
		default:
			fmt.Fprintf(Out, "  %-9s %s: %s on node %s, generation %d, %s, last end %s: %s\n", i.Verb, who, orNone(i.State), orNone(i.Node), i.From, failures, orNone(i.LastEnd), i.Why)
		}
		if i.LastEndRecord != "" {
			fmt.Fprintf(Out, "            the last end recorded, without its session: %s\n", i.LastEndRecord)
		}
	}
	fmt.Fprintln(Out, "diagnoses (controller:diagnoses):")
	if len(a.Diagnoses) == 0 {
		fmt.Fprintln(Out, "  none would open or end")
	}
	for _, d := range a.Diagnoses {
		fmt.Fprintf(Out, "  %-6s %s for %s/%s: %s\n", d.Verb, d.Code, d.Tenant, d.Workload, d.Why)
	}
	fmt.Fprintln(Out, "outcomes (controller:outcomes):")
	if len(a.Outcomes) == 0 {
		fmt.Fprintln(Out, "  none progressing")
	}
	for _, o := range a.Outcomes {
		changed := "unchanged"
		if o.Changed {
			changed = "changed"
		}
		verb := o.Verb
		switch o.Verb {
		case "fails at":
			verb = fmt.Sprintf("fails at %d ms", o.DueMs)
		case "fails":
			verb = fmt.Sprintf("fails now, at %d ms", o.DueMs)
		case "unchanged":
			// The marker would say it twice.
			verb, changed = "unchanged by the hypothesis", ""
			switch {
			case o.ReportDueMs > 0:
				verb += fmt.Sprintf(", converges at %d ms if still ready, else fails at %d ms", o.ReportDueMs, o.DueMs)
			case o.DueMs > 0:
				verb += fmt.Sprintf(", fails at %d ms unless a report converges it first", o.DueMs)
			}
		}
		if changed != "" {
			verb += " (" + changed + ")"
		}
		fmt.Fprintf(Out, "  %s %s/%s rev %s: %s: %s\n", o.Kind, o.Tenant, o.Object, orNone(o.TargetRev), verb, o.Why)
	}
	if len(a.Others) > 0 {
		fmt.Fprintln(Out, "other answers that differ:")
		for _, o := range a.Others {
			fmt.Fprintf(Out, "  %s for %s %s/%s: now %s; then %s\n", o.Controller, o.Kind, o.Tenant, o.Object, o.Now, o.Then)
		}
	}
	for _, n := range a.NotPrinted {
		fmt.Fprintf(Out, "not printed: %s\n", n)
	}
	fmt.Fprintf(Out, "facts on node %s, as the store records them (not predictions):\n", a.Node)
	if len(a.Volumes) == 0 && len(a.Gateways) == 0 {
		fmt.Fprintln(Out, "  no volume fixed there and no gateway")
	}
	for _, v := range a.Volumes {
		contents := "contents not yet reported"
		if v.Existing {
			contents = "contents existing"
		}
		fmt.Fprintf(Out, "  volume %s: %s, %d bytes, %s, %s, fixed on %s\n", v.Name, v.Class, v.SizeBytes, v.State, contents, a.Node)
	}
	for _, g := range a.Gateways {
		fmt.Fprintf(Out, "  gateway %s\n", g)
	}
	fmt.Fprintln(Out, "limits:")
	for _, l := range a.Limits {
		fmt.Fprintf(Out, "  - %s\n", l)
	}
}

func orNone(s string) string {
	if strings.TrimSpace(s) == "" {
		return "none"
	}
	return s
}
