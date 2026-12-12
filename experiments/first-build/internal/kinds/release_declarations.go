package kinds

import (
	"bytes"
	"fmt"
	"slices"
	"sort"
	"strings"
)

// A release's controller declarations on a store an older release made (plans/carry-forward.md,
// "Build log: controller declarations"). The finalize entry that brings the store forward writes
// this release's declaration for each seeded controller whose stored declaration differs or is
// missing, and retires each stored declaration this release no longer seeds, in the same entry
// as the kinds it brings forward. The comparison and the plan's lines are here; reading the
// store and building the entry's rows are admission's (admission/release.go and
// declarations.go).

// What a release does to one controller's declaration.
const (
	DeclAdd    = "add"    // the store holds no declaration for a controller the release seeds
	DeclChange = "change" // the stored declaration differs from the release's
	DeclRetire = "retire" // the store holds a declaration the release no longer seeds
)

// DeclStep is one controller's part of a release's plan.
type DeclStep struct {
	Name string
	Op   string // DeclAdd, DeclChange or DeclRetire
	// Want is this release's declaration, for DeclAdd and DeclChange. Have is the stored one,
	// for DeclChange and DeclRetire.
	Want, Have Declaration
	// Differ names the declaration's fields that differ, sorted (DeclChange).
	Differ []string
	// Unwritten are the decision kinds the stored declaration writes and this release's does
	// not: every kind it writes, for a controller retired. A row of one that the controller
	// wrote would be left with no controller that may change or end it.
	Unwritten []string
}

// PlanDeclarations compares this release's declarations with stored, the store's declarations
// by name. It gives one step for each seeded controller whose declaration is missing or
// differs, in the seed's order, then one for each stored declaration the seed no longer has,
// by name. Two declarations are the same when every field, as the seed writes it
// (Declaration.Fields), is the same JSON. No step means the store's declarations are this
// release's.
func PlanDeclarations(stored map[string]Declaration) []DeclStep {
	var out []DeclStep
	seeded := map[string]bool{}
	for _, d := range SeedDeclarations() {
		seeded[d.Name] = true
		have, ok := stored[d.Name]
		if !ok {
			out = append(out, DeclStep{Name: d.Name, Op: DeclAdd, Want: d})
			continue
		}
		want, got := d.Fields(), have.Fields()
		var differ []string
		for f := range want {
			if !bytes.Equal(want[f], got[f]) {
				differ = append(differ, f)
			}
		}
		if len(differ) == 0 {
			continue
		}
		sort.Strings(differ)
		var gone []string
		for _, k := range have.Writes {
			if !slices.Contains(d.Writes, k) {
				gone = append(gone, k)
			}
		}
		out = append(out, DeclStep{Name: d.Name, Op: DeclChange, Want: d, Have: have, Differ: differ, Unwritten: gone})
	}
	var retired []string
	for name := range stored {
		if !seeded[name] {
			retired = append(retired, name)
		}
	}
	sort.Strings(retired)
	for _, name := range retired {
		have := stored[name]
		out = append(out, DeclStep{Name: name, Op: DeclRetire, Have: have, Unwritten: append([]string{}, have.Writes...)})
	}
	return out
}

// Lines is the step as a release's plan prints it: a line naming the controller and what
// happens to its declaration, indented two spaces, then, for a change, one line for each field
// that differs, indented four, saying what it adds and removes.
func (s DeclStep) Lines() []string {
	switch s.Op {
	case DeclAdd:
		w := s.Want
		return []string{fmt.Sprintf("  + controller %s: declared (runs %s; acts on %s; writes %s)",
			s.Name, w.Runs, listOrNothing(w.ActsOn), listOrNothing(w.Writes))}
	case DeclRetire:
		return []string{fmt.Sprintf("  - controller %s: retired, since this release no longer seeds it", s.Name)}
	}
	out := []string{fmt.Sprintf("  ~ controller %s: its declaration changes in %s", s.Name, strings.Join(s.Differ, ", "))}
	h, w := s.Have, s.Want
	for _, f := range s.Differ {
		var parts []string
		switch f {
		case "runs":
			parts = []string{h.Runs + " -> " + w.Runs}
		case "budget":
			parts = []string{fmt.Sprintf("%d -> %d", h.Budget, w.Budget)}
		case "refill_ms":
			parts = []string{fmt.Sprintf("%d -> %d", h.RefillMs, w.RefillMs)}
		case "acts_on":
			parts = changed(h.ActsOn, w.ActsOn)
		case "observes":
			parts = changed(h.Observes, w.Observes)
		case "writes":
			parts = changed(h.Writes, w.Writes)
		case "diagnoses":
			parts = changed(h.Diagnoses, w.Diagnoses)
		case "reads":
			parts = append(readLines("-", w.Reads, h.Reads), readLines("+", h.Reads, w.Reads)...)
		case "due":
			key := func(d DeclDue) string {
				s := d.Kind
				if d.Field != "" {
					s += "." + d.Field
				}
				s += " (" + d.Form + ", " + d.Clock + " clock"
				if d.Duration != "" {
					s += ", " + d.Duration
				}
				return s + ")"
			}
			parts = changed(mapped(h.Due, key), mapped(w.Due, key))
		case "checks":
			key := func(c DeclCheck) string { return fmt.Sprintf("%s every %d ms", c.System, c.PeriodMs) }
			parts = changed(mapped(h.Checks, key), mapped(w.Checks, key))
		}
		if len(parts) == 0 {
			parts = []string{"its order changes"}
		}
		out = append(out, fmt.Sprintf("      %s: %s", f, strings.Join(parts, "; ")))
	}
	return out
}

func listOrNothing(xs []string) string {
	if len(xs) == 0 {
		return "nothing"
	}
	return strings.Join(xs, ", ")
}

func mapped[T any](xs []T, f func(T) string) []string {
	out := make([]string, 0, len(xs))
	for _, x := range xs {
		out = append(out, f(x))
	}
	return out
}

// changed lists what b removes from a ("- x") and adds to it ("+ y"), in each list's order.
func changed(a, b []string) []string {
	var out []string
	for _, x := range a {
		if !slices.Contains(b, x) {
			out = append(out, "- "+x)
		}
	}
	for _, x := range b {
		if !slices.Contains(a, x) {
			out = append(out, "+ "+x)
		}
	}
	return out
}

// readLines lists the reads of b that a lacks, each kind and path once with its fields, marked
// with sign: "+ gateway [(exists) sign_in_host] by self".
func readLines(sign string, a, b []DeclRead) []string {
	type key struct {
		kind, path string
		own        bool
	}
	var keys []key
	fields := map[key][]string{}
	for _, r := range b {
		if slices.Contains(a, r) {
			continue
		}
		k := key{r.Kind, r.Path, r.Own}
		if _, ok := fields[k]; !ok {
			keys = append(keys, k)
		}
		f := r.Field
		switch f {
		case FieldState:
			f = "(exists)"
		case FieldAny:
			f = "(any change)"
		}
		fields[k] = append(fields[k], f)
	}
	var out []string
	for _, k := range keys {
		own := ""
		if k.own {
			own = " (its own rows)"
		}
		out = append(out, fmt.Sprintf("%s %s [%s] by %s%s", sign, k.kind, strings.Join(fields[k], " "), k.path, own))
	}
	return out
}
