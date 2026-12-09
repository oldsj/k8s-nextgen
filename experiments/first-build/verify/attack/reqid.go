package main

// Second pass, at f285bcb: one request ID reused across apply, approve, apply of an approval and
// delete. A reuse for other content must be refused with P0701 and must change nothing; the same
// request again must replay the first reply.

func attackReqID() bool {
	ok := true
	tf, tok := makeTokens("reqid", "owner")
	s := newServer("reqid", tf, nil)
	s.start()
	defer func() { s.stop() }()
	o := s.as(tok["owner"])
	o.tenant("q", "root")
	o.must("q", wl("base"))
	expect := func(what string, code int, r result, want string) {
		got := r.codes()
		if code == 200 {
			got = "committed"
			if r.Replayed {
				got = "replayed"
			}
		}
		say("%-72s -> HTTP %d %s", what, code, firstLine(r.Error, got))
		if want != "" && got != want {
			broke(&ok, "%s: want %s, got HTTP %d %s", what, want, code, got)
		}
	}
	exists := func(name string) bool { _, c := o.get("q", "workload", name); return c == 200 }

	// Apply first.
	R := newID()
	code, r, _ := o.apply("q", R, wl("a1"))
	expect("apply put a1 with R", code, r, "committed")
	code, r, _ = o.apply("q", R, del("workload", "a1"))
	expect("apply delete a1 with R", code, r, "P0701")
	code, r, _ = o.approve("q", R, wl("a1"))
	expect("approve put a1 with R", code, r, "P0701")
	code, r, _ = o.approve("q", R, del("workload", "a1"))
	expect("approve delete a1 with R", code, r, "P0701")
	code, r, _ = o.apply("q", R, wl("a1"))
	expect("apply put a1 with R again", code, r, "replayed")
	if !exists("a1") {
		broke(&ok, "a1 is gone after the refused reuses")
	}

	// Approve first.
	R2 := newID()
	code, ra, _ := o.approve("q", R2, del("workload", "base"))
	expect("approve delete base with R2", code, ra, "committed")
	code, r, _ = o.apply("q", R2, del("workload", "base"))
	expect("apply delete base with R2", code, r, "P0701")
	code, r, _ = o.applyApproval("q", R2, ra.Approval)
	expect("apply the approval with R2", code, r, "P0701")
	code, r, _ = o.approve("q", R2, del("workload", "base"))
	expect("approve delete base with R2 again", code, r, "replayed")
	if r.Approval != ra.Approval {
		broke(&ok, "the replayed approve named approval %q, not %q", r.Approval, ra.Approval)
	}
	if !exists("base") {
		broke(&ok, "base was deleted by a refused reuse")
	}

	// Apply of an approval first.
	R3 := newID()
	_, ra2, _ := o.approve("q", "", wl("viaok"))
	_, rb2, _ := o.approve("q", "", wl("viaother"))
	code, r, _ = o.applyApproval("q", R3, ra2.Approval)
	expect("apply approval A (put viaok) with R3", code, r, "committed")
	code, r, _ = o.applyApproval("q", R3, rb2.Approval)
	expect("apply approval B (put viaother) with R3", code, r, "P0701")
	code, r, _ = o.apply("q", R3, wl("viaok"))
	expect("apply put viaok (A's changeset) with R3", code, r, "P0701")
	code, r, _ = o.approve("q", R3, wl("viaok"))
	expect("approve put viaok with R3", code, r, "P0701")
	code, r, _ = o.applyApproval("q", R3, ra2.Approval)
	expect("apply approval A with R3 again", code, r, "replayed")
	if exists("viaother") {
		broke(&ok, "viaother was written by a refused reuse")
	}

	// Delete first, then the reverse put.
	R4 := newID()
	o.must("q", wl("gone"))
	code, r, _ = o.apply("q", R4, del("workload", "gone"))
	expect("apply delete gone with R4", code, r, "committed")
	code, r, _ = o.apply("q", R4, wl("gone"))
	expect("apply put gone with R4", code, r, "P0701")
	if exists("gone") {
		broke(&ok, "gone came back through a refused reuse")
	}

	// A refused request, then other content with its ID.
	R5 := newID()
	code, r, _ = o.apply("q", R5, put("workload", "bad", map[string]any{"image": 5}))
	expect("apply an invalid put with R5", code, r, "P0102")
	code, r, _ = o.apply("q", R5, wl("good"))
	expect("then a valid put good with R5", code, r, "")
	code, r, _ = o.apply("q", R5, put("workload", "bad", map[string]any{"image": 5}))
	expect("then the invalid put again with R5", code, r, "")

	// All of it after a restart.
	s.stop()
	s.start()
	o = s.as(tok["owner"])
	code, r, _ = o.apply("q", R, del("workload", "a1"))
	expect("after a restart: apply delete a1 with R", code, r, "P0701")
	code, r, _ = o.applyApproval("q", R2, ra.Approval)
	expect("after a restart: apply the approval with R2", code, r, "P0701")
	code, r, _ = o.approve("q", R2, del("workload", "base"))
	expect("after a restart: approve delete base with R2 again", code, r, "replayed")
	invariants(&ok, o, "after the request ID reuses")
	return ok
}
