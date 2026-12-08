package main

import "fmt"

func kindDef(fields ...map[string]any) map[string]any {
	return map[string]any{"class": "declared", "fields": fields}
}

func fnote(name string) map[string]any {
	return map[string]any{"name": name, "type": map[string]any{"base": "string", "max_len": 64}, "effect": "live"}
}

// attackKinds: ways round step 8 (refusals of kind changes, ADR 0001) and step 9 (the schema
// budget, ADR 0012).
func attackKinds() bool {
	ok := true
	tf, tok := makeTokens("kinds", "owner")
	s := newServer("kinds", tf, nil)
	s.start()
	o := s.as(tok["owner"])
	o.tenant("k", "root")
	o.tenant("sub", "root/k")
	try := func(what, tenant string, want string, ch ...chg) result {
		before := o.status()
		code, r, _ := o.apply(tenant, "", ch...)
		after := o.status()
		got := r.codes()
		if code == 200 {
			got = "committed"
		}
		say("%-70s -> HTTP %d %s; schema_objects %v -> %v", what, code, firstLine(r.Error, got), before["schema_objects"], after["schema_objects"])
		if want != "" && got != want {
			broke(&ok, "%s: want %s, got %s", what, want, got)
		}
		return r
	}

	// Step 8's refusals, by other routes.
	try("create kind fresh and put an object of it, one changeset", "k", "P0202",
		put("kind", "fresh", kindDef(fnote("note"))), put("fresh", "x", map[string]any{"note": "hi"}))
	try("create kind twice in one changeset, different fields", "k", "P0201",
		put("kind", "dup", kindDef(fnote("a"))), put("kind", "dup", kindDef(fnote("b"))))
	try("put kind workload in root with only its last field", "root", "",
		put("kind", "workload", map[string]any{"class": "declared", "converges": "controller", "fields": []map[string]any{
			{"name": "stop_grace", "type": map[string]any{"base": "quantity", "unit": "duration", "max": 300000}, "default": "10s", "effect": "live"}}}))
	try("put kind workload in tenant k (a tenant kind shadowing a release kind)", "k", "P0207",
		put("kind", "workload", kindDef(fnote("image"))))
	try("put kind outcome in tenant k/sub", "k/sub", "P0207",
		put("kind", "outcome", kindDef(fnote("note"))))
	try("put kind tenant in root with description renamed", "root", "",
		put("kind", "tenant", map[string]any{"class": "declared", "fields": []map[string]any{
			{"id": 1, "name": "summary", "type": map[string]any{"base": "string", "max_len": 1024}, "effect": "live"}}}))
	try("delete kind workload", "root", "", del("kind", "workload"))
	try("put an outcome object directly", "k", "P0206", put("outcome", "o1", map[string]any{"changeset": "x", "target": "y", "target_rev": "1.1", "state": "converged"}))

	// P0207 in the other direction: a child tenant's kind first, then the parent's. Second
	// pass: this is now refused (finding 10), and the check is that it stays refused, from the
	// parent and from the grandparent, while a sibling tenant may still use the name.
	o.tenant("sib", "root/k")
	o.tenant("deep", "root/k/sub")
	try("kind shadow in k/sub/deep first", "k/sub/deep", "committed", put("kind", "shadow", kindDef(fnote("child"))))
	try("then kind shadow in k/sub (the parent)", "k/sub", "P0207", put("kind", "shadow", kindDef(fnote("parent"))))
	try("then kind shadow in k (the grandparent)", "k", "P0207", put("kind", "shadow", kindDef(fnote("parent"))))
	try("then kind shadow in root", "root", "P0207", put("kind", "shadow", kindDef(fnote("parent"))))
	try("then kind shadow in k/sib (a sibling, not above)", "k/sib", "committed", put("kind", "shadow", kindDef(fnote("sibling"))))
	try("a second revision of shadow in k/sub/deep (kind changes are stage 3)", "k/sub/deep", "P0504", put("kind", "shadow", kindDef(fnote("child"), fnote("more"))))
	try("both in one changeset: kind twin in k and in a new child", "k", "",
		put("tenant", "kid", map[string]any{"description": "x"}), put("kind", "twin", kindDef(fnote("a"))))
	try("then kind twin in k/kid (below k's twin)", "k/kid", "P0207", put("kind", "twin", kindDef(fnote("b"))))

	// Step 9: the schema budget, counted against what the file really gains.
	have := o.status()["schema_objects"]
	s.stop()
	s.flags = []string{"--schema-budget", fmt.Sprint(int(have) + 12)}
	s.start()
	o = s.as(tok["owner"])
	try(fmt.Sprintf("budget %d: two kinds in one changeset (needs 10 of 12 left)", int(have)+12), "k", "committed",
		put("kind", "b1", kindDef(fnote("a"))), put("kind", "b2", kindDef(fnote("a"))))
	var many []map[string]any
	for i := 0; i < 200; i++ {
		many = append(many, map[string]any{"name": fmt.Sprintf("r%d", i), "type": map[string]any{"base": "ref", "ref": "workload"}, "effect": "live"})
	}
	try("a kind with 200 reference fields (2 left)", "k", "P0601", put("kind", "b3", kindDef(many...)))
	try("one kind in k and one in k/sub, one changeset each, 2 left", "k/sub", "P0601", put("kind", "b4", kindDef(fnote("a"))))
	after := o.status()["schema_objects"]
	if after > float64(int(have)+12) {
		broke(&ok, "schema_objects %v is over the budget %d", after, int(have)+12)
	}
	invariants(&ok, o, "after the kind attacks")
	s.stop()
	return ok
}
