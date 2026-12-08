package main

// Added by the builder after verification: one attack that rechecks the code defects
// REPORT.md found (findings 2, 3, 6, 9, 10 and 11), against a real server. The fair queue
// (finding 1) is fairsim's S3 and S2b and fair's closed-loop cases; the damaged database is
// scripts/stage1.sh step 1.

import (
	"fmt"
	"os/exec"
	"path/filepath"
)

func attackFixes() bool {
	ok := true
	tf, tok := makeTokens("fixes", "owner", "second")
	s := newServer("fixes", tf, nil)
	s.start()
	defer s.stop()
	o := s.as(tok["owner"])
	o.tenant("fx", "root")
	want := func(what string, code int, r result, wantCode int, wantRej string) {
		say("%s: HTTP %d %s", what, code, firstLine(r.Error, r.short()))
		if code != wantCode || (wantRej != "" && r.codes() != wantRej) {
			broke(&ok, "%s: want HTTP %d %s, got HTTP %d %s", what, wantCode, wantRej, code, r.codes())
		}
	}

	// Finding 9: a person named like an agent's actor is refused.
	f := filepath.Join(*work, "fixes-tokens", "tokens")
	out, err := exec.Command(*bin, "token", "add", "--file", f, "--person", "owner via agent-a", "--role", "admin").CombinedOutput()
	say("token add --person \"owner via agent-a\": %v %s", err, firstLine(string(out), ""))
	if err == nil {
		broke(&ok, "a person named \"owner via agent-a\" was given a token")
	}

	// Finding 2: an apply with an approve's request ID is other content.
	R := newID()
	code, r, _ := o.approve("fx", R, wl("viaapprove"))
	want("approve viaapprove with R", code, r, 200, "")
	code, r, _ = o.apply("fx", R, wl("viaapprove"))
	want("apply the same changeset with R", code, r, 409, "P0701")

	// Finding 3: the engine's column limit, and finding 11: field identities.
	kind := func(name string, n int, first map[string]any) chg {
		var fields []map[string]any
		if first != nil {
			fields = append(fields, first)
		}
		for i := len(fields); i < n; i++ {
			fields = append(fields, map[string]any{"name": fmt.Sprintf("f%d", i), "type": map[string]any{"base": "int"}, "effect": "live"})
		}
		return put("kind", name, map[string]any{"class": "declared", "fields": fields})
	}
	before := o.status()["failed_entries"]
	code, r, _ = o.apply("fx", "", kind("wide1000", 1000, nil))
	want("a kind of 1,000 fields", code, r, 200, "")
	code, r, _ = o.apply("fx", "", put("wide1000", "w", map[string]any{"f0": 1, "f999": 2}))
	want("  an object of it, with two of its 1,000 optional fields set", code, r, 200, "")
	for _, n := range []int{1001, 1992, 2100} {
		code, r, _ = o.apply("fx", "", kind(fmt.Sprintf("wide%d", n), n, nil))
		want(fmt.Sprintf("a kind of %d fields", n), code, r, 409, "P0104")
	}
	code, r, _ = o.apply("fx", "", kind("wrap", 3, map[string]any{"id": 4294967295, "name": "a", "type": map[string]any{"base": "int"}, "effect": "live"}))
	want("a field identity of 4294967295", code, r, 409, "P0104")
	code, r, _ = o.apply("fx", "", kind("top", 2, map[string]any{"id": 1000000, "name": "a", "type": map[string]any{"base": "int"}, "effect": "live"}))
	want("a field identity of 1,000,000, then one without", code, r, 409, "P0104")
	if after := o.status()["failed_entries"]; after != before {
		broke(&ok, "failed_entries went from %v to %v", before, after)
	}

	// Finding 10: P0207 below as well as above.
	o.tenant("sub", "root/fx")
	code, r, _ = o.apply("fx/sub", "", kind("shadow", 1, nil))
	want("kind shadow in fx/sub", code, r, 200, "")
	code, r, _ = o.apply("fx", "", kind("shadow", 1, nil))
	want("then kind shadow in fx, above it", code, r, 409, "P0207")

	// Finding 6: a read over its budget is R0101 and 422, not 429.
	calls := make([]string, 10001)
	for i := range calls {
		calls[i] = "t"
	}
	code, r, _ = o.apply("fx", "", wl("trap", calls...))
	want("a workload with 10,001 references", code, r, 422, "R0101")

	// Finding 6: changesets in a tenant with more than 10,000 outcome rows.
	o.tenant("busy", "root")
	for c := 0; c < 11; c++ {
		var ch []chg
		for i := 0; i < 1000; i++ {
			ch = append(ch, wl(fmt.Sprintf("b%d-%d", c, i)))
		}
		o.must("busy", ch...)
	}
	cs := o.changesets("busy")
	total := 0
	for _, c := range cs {
		total += c.Outcomes
	}
	say("changesets in busy, with 11,000 outcome rows: %d changesets, %d outcomes", len(cs), total)
	if len(cs) != 11 || total != 11000 {
		broke(&ok, "changesets in a busy tenant: %d changesets, %d outcomes", len(cs), total)
	}
	invariants(&ok, o, "after the fixes")
	return ok
}
