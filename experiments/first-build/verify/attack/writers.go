package main

// attackWriters: one writer per object (ADR 0004) through every route, and request IDs
// (ADR 0027) across actors, tenants, operations and a restart.
func attackWriters() bool {
	ok := true
	tf, tok := makeTokens("writers", "owner", "second", "owner/agent-a", "owner via agent-a")
	s := newServer("writers", tf, nil)
	s.start()
	defer func() { s.stop() }()
	o, sc, ag, col := s.as(tok["owner"]), s.as(tok["second"]), s.as(tok["owner/agent-a"]), s.as(tok["owner via agent-a"])
	o.tenant("w", "root")
	o.tenant("w2", "root")
	o.must("w", wl("api"), wl("web", "api"))
	apiID := func() string { x, _ := o.get("w", "workload", "api"); return x.ID }
	api0 := apiID()

	expect := func(what string, code int, r result, wantCode string) {
		got := r.codes()
		if code == 200 {
			got = "committed:" + r.short()
		}
		say("%-62s -> HTTP %d %s", what, code, firstLine(r.Error, got))
		if wantCode != "" && got != wantCode {
			broke(&ok, "%s: want %s, got HTTP %d %s", what, wantCode, code, got)
		}
	}
	code, r, _ := sc.apply("w", "", put("workload", "api", map[string]any{"image": "evil:1"}))
	expect("second puts owner's api", code, r, "P0401")
	code, r, _ = sc.apply("w", "", del("workload", "api"))
	expect("second deletes owner's api", code, r, "P0401")
	code, r, _ = sc.apply("w", "", wl("mine"), put("workload", "web", map[string]any{"image": "evil:1"}))
	_, mine := o.get("w", "workload", "mine")
	expect("second: a changeset of its own new object and owner's web", code, r, "P0401")
	say("    second's own object from that changeset: GET %d (404 = not written)", mine)
	code, r, _ = sc.apply("root", "", put("tenant", "w", map[string]any{"description": "taken"}))
	expect("second puts owner's tenant w (in root)", code, r, "P0401")

	// Approvals: made by one actor, applied by another.
	_, ra, _ := o.approve("w", "", put("workload", "api", map[string]any{"image": "docker.io/library/busybox:1.38", "calls": []string{}}))
	code, r, _ = sc.applyApproval("w", "", ra.Approval)
	expect("owner approves a change to api; second applies the approval", code, r, "P0401")
	_, ra, _ = o.approve("w", "", wl("fresh"))
	code, r, _ = sc.applyApproval("w", "", ra.Approval)
	fr, _ := o.get("w", "workload", "fresh")
	expect("owner approves a new object fresh; second applies it", code, r, "")
	say("    fresh's writer: %q (the approval was owner's)", fr.Writer)
	if code == 200 && fr.Writer != "owner" {
		say("    NOTE: an approval does not bind who applies it; the applier becomes the writer")
	}
	code, r, _ = sc.approve("w", "", put("workload", "api", map[string]any{"image": "evil:2"}))
	expect("second approves a change to owner's api", code, r, "P0401")

	// Kinds.
	k := func(desc string) chg {
		return put("kind", "okind", map[string]any{"class": "declared", "fields": []map[string]any{
			{"name": "note", "type": map[string]any{"base": "string", "max_len": 64}, "effect": "live"}, {"name": desc, "type": map[string]any{"base": "int"}, "effect": "live"}}})
	}
	o.must("w", k("a"))
	code, r, _ = sc.apply("w", "", k("a"))
	expect("second puts owner's kind okind, identical", code, r, "")
	code, r, _ = sc.apply("w", "", k("b"))
	expect("second puts owner's kind okind, changed", code, r, "")

	// References: another writer pins your object, or takes the name your reference waits on.
	sc.must("w", wl("pin", "api"))
	code, r, _ = o.apply("w", "", del("workload", "web"), del("workload", "api"))
	expect("second's pin calls api; owner deletes web and api", code, r, "")
	if r.codes() == "P0301" {
		say("    NOTE: another writer's reference stops the owner deleting the owner's own object")
	}
	o.must("w", wl("worker", "q2"))
	sc.must("w", wl("q2"))
	wk, _ := o.get("w", "workload", "worker")
	q2, _ := o.get("w", "workload", "q2")
	res := ""
	for _, x := range wk.Refs {
		res += x.Name + "->" + x.Target + " "
	}
	say("owner's worker calls q2 (unresolved); second creates q2: worker's refs %s; q2 %s writer %s", res, q2.ID, q2.Writer)
	if len(wk.Refs) > 0 && wk.Refs[0].Target == q2.ID {
		say("    NOTE: another writer's put changed what owner's object refers to (store_refs row of owner's object)")
	}

	// Request IDs.
	R := newID()
	code, r, _ = o.apply("w", R, wl("r1"))
	expect("owner applies r1 with R", code, r, "")
	code, r, _ = sc.apply("w", R, wl("r2"))
	expect("second applies r2 with the same R", code, r, "")
	code, r, _ = o.apply("w2", R, wl("r1"))
	expect("owner applies the same r1 with R in tenant w2", code, r, "P0701")
	code, r, _ = ag.apply("w", R, wl("r1"))
	expect("owner via agent-a applies r1 with R", code, r, "")
	s.stop()
	s.start()
	o, sc, ag, col = s.as(tok["owner"]), s.as(tok["second"]), s.as(tok["owner/agent-a"]), s.as(tok["owner via agent-a"])
	code, r, _ = o.apply("w", R, wl("r1"))
	expect("after a restart, owner applies r1 with R again", code, r, "")
	if !r.Replayed {
		broke(&ok, "the retry after a restart did not replay")
	}

	// Approve and apply share the request ID scope, and the content hash leaves out which one.
	R2 := newID()
	code, r, _ = o.approve("w", R2, wl("viaapprove"))
	expect("owner approves viaapprove with R2", code, r, "")
	code, r, _ = o.apply("w", R2, wl("viaapprove"))
	_, got := o.get("w", "workload", "viaapprove")
	expect("owner applies the same changeset with R2", code, r, "")
	say("    viaapprove exists: GET %d; the reply's changeset %q, approval %q, replayed %v", got, r.Changeset, r.Approval, r.Replayed)
	if code == 200 && got != 200 {
		broke(&ok, "an apply with an approve's request ID was answered with the approve's reply: HTTP 200 and nothing applied")
	}

	// A person whose name is another actor's "person via agent" form.
	R3 := newID()
	code, r, _ = ag.apply("w", R3, wl("agentmade"))
	expect("owner via agent-a applies agentmade with R3", code, r, "")
	code, r, _ = col.apply("w", R3, wl("agentmade"))
	expect("the person named \"owner via agent-a\" applies it with R3", code, r, "")
	if r.Replayed {
		say("    NOTE: two principals share one request ID scope, because the actor is a formatted string")
	}
	code, r, _ = col.apply("w", "", put("workload", "agentmade", map[string]any{"image": "evil:3"}))
	expect("the person named \"owner via agent-a\" puts agentmade", code, r, "P0401")
	_ = api0
	invariants(&ok, o, "after the writer attacks")
	return ok
}

func firstLine(s, alt string) string {
	if s == "" {
		return alt
	}
	for i, c := range s {
		if c == '\n' {
			return s[:i]
		}
	}
	if len(s) > 160 {
		return s[:160]
	}
	return s
}
