package cli

import (
	"flag"
	"fmt"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/kinds"
)

// The controller runtime's commands (plans/controllers.md, slice 2).

const (
	ControllersUsage = "controllers [--order]"
	WaitsUsage       = "waits [--reports]"
	AuditUsage       = "audit"
)

// Controllers prints each controller's declaration: what it acts on, reads, observes, writes
// and waits for, its declaration's revision and its place in the derived order. --order
// prints the names alone, in the order.
func Controllers(args []string) int {
	fs := flag.NewFlagSet("controllers", flag.ContinueOnError)
	order := fs.Bool("order", false, "print the names alone, in the derived order")
	cf := connFlags(fs)
	if _, err := Parse(fs, args); err != nil {
		return usageErr("controllers", err.Error())
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	cs, err := c.Controllers(cx)
	if err != nil {
		return fail(err)
	}
	list := func(xs []string) string {
		if len(xs) == 0 {
			return "nothing"
		}
		return strings.Join(xs, ", ")
	}
	for _, ci := range cs {
		if *order {
			fmt.Fprintln(Out, ci.Name)
			continue
		}
		// The budget is enforced by the runtime; a controller that does not run on it declares
		// one and is not held.
		enforced := ""
		if ci.Runs != kinds.RunsRuntime {
			enforced = ", declared and not enforced: it does not run on the runtime"
		}
		fmt.Fprintf(Out, "%d %s: runs %s, declaration revision %s, budget %d decisions for one object and one more every %d ms%s\n",
			ci.Place, ci.Name, ci.Runs, ci.Rev, ci.Budget, ci.RefillMs, enforced)
		fmt.Fprintf(Out, "    acts on: %s\n", list(ci.ActsOn))
		// One line per kind and path, with its fields.
		type key struct{ kind, path string }
		var keys []key
		fields := map[key][]string{}
		for i, r := range ci.Reads {
			k := key{r.Kind, r.Path}
			if i < len(ci.Own) && ci.Own[i] {
				k.path += " (its own rows)"
			}
			if _, ok := fields[k]; !ok {
				keys = append(keys, k)
			}
			f := r.Field
			switch f {
			case kinds.FieldState:
				f = "(exists)"
			case kinds.FieldAny:
				f = "(any change)"
			}
			fields[k] = append(fields[k], f)
		}
		for _, k := range keys {
			fmt.Fprintf(Out, "    reads: %s [%s] by %s\n", k.kind, strings.Join(fields[k], " "), k.path)
		}
		fmt.Fprintf(Out, "    observes: %s\n", list(ci.Observes))
		fmt.Fprintf(Out, "    writes: %s\n", list(ci.Writes))
		for _, d := range ci.Due {
			f := d.Kind
			if d.Field != "" {
				f += "." + d.Field
			}
			line := fmt.Sprintf("    waits: %s (%s, %s clock", f, d.Form, d.Clock)
			if d.Duration != "" {
				line += ", " + d.Duration
			}
			fmt.Fprintln(Out, line+")")
		}
		if len(ci.Diagnoses) > 0 {
			fmt.Fprintf(Out, "    diagnoses: %s\n", list(ci.Diagnoses))
		}
	}
	return ExitOK
}

// Waits lists the due times the runtime holds, soonest first: controller, object, time,
// clock and reason.
func Waits(args []string) int {
	fs := flag.NewFlagSet("waits", flag.ContinueOnError)
	reports := fs.Bool("reports", false, "also list when each counted fresh report goes stale: the controllers that read it are invoked then, unless the node reports before")
	cf := connFlags(fs)
	if _, err := Parse(fs, args); err != nil {
		return usageErr("waits", err.Error())
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	ws, err := c.Waits(cx, *reports)
	if err != nil {
		return fail(err)
	}
	for _, w := range ws {
		f := w.Kind
		if w.Field != "" {
			f += "." + w.Field
		}
		fmt.Fprintf(Out, "%s %s %s: due at %d ms on the %s clock, in %d ms (%s, %s): %s\n", w.Controller, w.Object, w.ID, w.AtMs, w.Clock, w.InMs, f, w.Form, w.Reason)
	}
	return ExitOK
}

// Audit runs the audit scan and prints one line per controller. It exits non-zero when the
// scan made a decision: a trigger was missed (C0102).
func Audit(args []string) int {
	fs := flag.NewFlagSet("audit", flag.ContinueOnError)
	cf := connFlags(fs)
	if _, err := Parse(fs, args); err != nil {
		return usageErr("audit", err.Error())
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	r, err := c.Audit(cx)
	if err != nil {
		return fail(err)
	}
	missed := 0
	for _, l := range r.Lines {
		fmt.Fprintf(Out, "%s: %d objects scanned, %d decisions\n", l.Controller, l.Objects, l.Decisions)
		for _, m := range l.Missed {
			fmt.Fprintln(Out, "    "+m)
		}
		missed += l.Decisions
	}
	if missed > 0 {
		fmt.Fprintf(Err, "nextgen audit: the scan made %d decisions, so a trigger was missed\n", missed)
		return ExitError
	}
	return ExitOK
}
