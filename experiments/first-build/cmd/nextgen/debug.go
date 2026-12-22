package main

import (
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"sort"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/release"
	"github.com/oldsj/k8s-nextgen/internal/rev"
)

const debugUsage = "debug seed [--hash|--check] | " + debugStoreUsage + " | debug validate -f FILE | debug fairq | debug dbcheck --db FILE [--check full|quick] | debug decide [--dir D] | " + debugDNSTXTUsage + " | " + debugConformanceUsage + " | " + debugBudgetsUsage + " | " + debugReleasePlanUsage

func runDebug(args []string) int {
	if len(args) == 0 {
		fmt.Fprintln(os.Stderr, "usage: nextgen "+debugUsage)
		return exitError
	}
	switch args[0] {
	case "seed":
		return debugSeed(args[1:])
	case "budgets":
		return debugBudgets(args[1:])
	case "validate":
		return debugValidate(args[1:])
	case "fairq":
		return debugFairq(args[1:])
	case "store":
		return debugStore(args[1:])
	case "dbcheck":
		return debugDBCheck(args[1:])
	case "protocol":
		return debugProtocol(args[1:])
	case "release-plan":
		return debugReleasePlan(args[1:])
	case "decide":
		return debugDecide(args[1:])
	case "clock":
		return debugClock(args[1:])
	case "conformance":
		return debugConformance(args[1:])
	case "dns-txt":
		return debugDNSTXT(args[1:])
	case "path": // hidden: the path between nodes, driven by hand (debug_path.go)
		return debugPath(args[1:])
	case "tap": // hidden: a test hook (debug_tap.go)
		return debugTap(args[1:])
	case "tls": // hidden: a test hook (debug_tls.go)
		return debugTLS(args[1:])
	case "bind": // hidden: a test hook (debug_bind.go)
		return debugBind(testToken(args[1:])) // a test tool: it keeps --token, and takes NEXTGEN_TOKEN
	}
	fmt.Fprintf(os.Stderr, "nextgen debug: no command %q\n", args[0])
	return exitError
}

// debugSeed prints the bootstrap entry as the leader would propose it, then its canonical diff.
// --hash prints the seed's hash; --check compares it with this release's pin and prints
// "ok HASH", or fails naming both (plans/stage3.md, decision 7): a seed change made without a
// release bump fails it.
func debugSeed(args []string) int {
	switch {
	case len(args) == 1 && args[0] == "--hash":
		fmt.Println(kinds.SeedHash())
		return exitOK
	case len(args) == 1 && args[0] == "--check":
		// CheckSeedPin also checks the seed's controller declarations (kinds/controllers.go).
		if err := kinds.CheckSeedPin(release.Version); err != nil {
			fmt.Fprintln(os.Stderr, "nextgen debug seed:", err)
			return exitError
		}
		fmt.Println("ok", kinds.SeedHash())
		return exitOK
	case len(args) > 0:
		fmt.Fprintln(os.Stderr, "usage: nextgen debug seed [--hash|--check]")
		return exitError
	}
	s := kinds.Seed(rev.First)
	e := entry.FromSeed(s)
	b, err := entry.Encode(e)
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen debug seed:", err)
		return exitError
	}
	if _, err := entry.Decode(b); err != nil {
		fmt.Fprintln(os.Stderr, "nextgen debug seed: the entry does not decode:", err)
		return exitError
	}
	diff, sum, err := entry.Canonical(e, entry.MapNames{})
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen debug seed:", err)
		return exitError
	}
	fmt.Printf("bootstrap entry: %d bytes, %d kind revisions, %d rows, generation %d\n",
		len(b), len(e.KindRevs), len(e.Rows), e.Gen)
	for _, r := range e.Rows {
		kr, _ := s.KindRevByID(r.KindRev)
		fmt.Printf("  + %s %s %s rev %s\n", kr.Name, r.Name, r.ID, r.Rev)
	}
	fmt.Println()
	fmt.Println(indent(b))
	fmt.Println()
	fmt.Println("canonical diff:")
	fmt.Println(string(diff))
	fmt.Println(sum)
	return exitOK
}

type changeset struct {
	Changes []struct {
		Op     string                     `json:"op"`
		Kind   string                     `json:"kind"`
		Name   string                     `json:"name"`
		Fields map[string]json.RawMessage `json:"fields"`
	} `json:"changes"`
}

// debugValidate checks each change's fields against the in-memory seed's kinds: kinds.Validate
// for objects, kinds.CheckKind for kinds. It reads no store, so it checks no name, writer or
// reference target.
func debugValidate(args []string) int {
	fs := flag.NewFlagSet("debug validate", flag.ContinueOnError)
	file := fs.String("f", "", "a changeset as JSON")
	if fs.Parse(args) != nil || *file == "" {
		fmt.Fprintln(os.Stderr, "usage: nextgen debug validate -f FILE")
		return exitError
	}
	raw, err := os.ReadFile(*file)
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen debug validate:", err)
		return exitError
	}
	var cs changeset
	if err := json.Unmarshal(raw, &cs); err != nil {
		fmt.Fprintf(os.Stderr, "nextgen debug validate: %s is not a changeset: %v\n", *file, err)
		return exitError
	}
	s := kinds.Seed(rev.First)
	var rej []kinds.Rejection
	for i, c := range cs.Changes {
		if c.Op != "put" {
			rej = append(rej, kinds.Rejection{Code: "P0203", Object: c.Name,
				Message: fmt.Sprintf("change %d: debug validate checks puts only, got %q", i+1, c.Op)})
			continue
		}
		kr, ok := s.Kind(c.Kind)
		if !ok {
			rej = append(rej, kinds.Rejection{Code: "P0202", Object: c.Name,
				Message: fmt.Sprintf("there is no kind %q in the seed", c.Kind)})
			continue
		}
		if c.Kind == "kind" {
			var prev *kinds.KindRev
			if p, ok := s.Kind(c.Name); ok {
				prev = &p
			}
			in, _ := json.Marshal(c.Fields)
			got, r := kinds.CheckKind(in, prev)
			for i := range r {
				if r[i].Object == "" {
					r[i].Object = c.Name
				}
			}
			rej = append(rej, r...)
			if len(r) == 0 {
				if prev != nil {
					fmt.Printf("= kind %s (unchanged)\n", c.Name)
				} else {
					got.Name = c.Name
					fmt.Printf("+ kind %s\n", c.Name)
					printFields(kinds.KindRev{Fields: kindKindFields(s)}, got.Values())
				}
			}
			continue
		}
		vals, r := kinds.Validate(kr, c.Fields)
		for i := range r {
			r[i].Object = c.Name
		}
		rej = append(rej, r...)
		if len(r) == 0 {
			fmt.Printf("+ %s %s\n", c.Kind, c.Name)
			printFields(kr, vals)
		}
	}
	for _, r := range rej {
		fmt.Println(r)
	}
	if len(rej) > 0 {
		return exitRejected
	}
	return exitOK
}

func kindKindFields(s kinds.SeedSet) []kinds.Field {
	kk, _ := s.Kind("kind")
	return kk.Fields
}

func printFields(kr kinds.KindRev, vals map[kinds.FieldID]kinds.Value) {
	ids := make([]kinds.FieldID, 0, len(vals))
	for id := range vals {
		ids = append(ids, id)
	}
	sort.Slice(ids, func(i, j int) bool { return ids[i] < ids[j] })
	for _, id := range ids {
		f, _ := kr.Field(id)
		b, _ := json.Marshal(vals[id])
		fmt.Printf("    %s (field %d) = %s\n", f.Name, id, b)
	}
}

func indent(b []byte) string {
	var out bytes.Buffer
	if json.Indent(&out, b, "", "  ") != nil {
		return string(b)
	}
	return strings.TrimRight(out.String(), "\n")
}
