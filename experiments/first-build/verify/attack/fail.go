package main

import (
	"fmt"
	"math/rand"
	"sync"
	"sync/atomic"
	"time"
)

// attackFail tries to make a committed entry fail to apply (ADR 0009, "A committed entry
// always applies"): first targeted entries the applier can refuse and admission does not
// check, then random concurrent changesets from three actors.
func attackFail() bool {
	ok := true
	tf, tok := makeTokens("fail", "owner", "second", "owner/agent-a")
	s := newServer("fail", tf, nil)
	s.start()
	defer s.stop()
	o := s.as(tok["owner"])
	o.tenant("fz", "root")

	// 1. A kind wider than SQLite's column limit (SQLITE_MAX_COLUMN, 2000 by default).
	// Admission sets no limit on a kind's fields; its table has 9 system columns.
	for _, n := range []int{1990, 1991, 1992, 2100} {
		var fields []map[string]any
		for i := 0; i < n; i++ {
			fields = append(fields, map[string]any{"name": fmt.Sprintf("f%d", i), "type": map[string]any{"base": "int"}, "effect": "live"})
		}
		before := o.status()
		code, r, err := o.apply("fz", newID(), put("kind", fmt.Sprintf("wide%d", n), map[string]any{"class": "declared", "fields": fields}))
		after := o.status()
		say("kind with %d fields (%d columns): HTTP %d %v %s; failed_entries %v -> %v, last %v -> %v",
			n, n+9, code, err, r.short(), before["failed_entries"], after["failed_entries"], before["last"], after["last"])
		if after["failed_entries"] > before["failed_entries"] {
			broke(&ok, "a kind with %d fields was admitted and its entry failed to apply", n)
		}
	}

	// 2. A field identity at the top of its range: the next identity wraps to 0.
	code, r, err := o.apply("fz", "", put("kind", "wrap", map[string]any{"class": "declared", "fields": []map[string]any{
		{"id": 4294967295, "name": "a", "type": map[string]any{"base": "int"}, "effect": "live"},
		{"name": "b", "type": map[string]any{"base": "int"}, "effect": "live"},
		{"name": "c", "type": map[string]any{"base": "int"}, "effect": "live"}}}))
	say("kind with field identity 4294967295, then two without: HTTP %d %v %s", code, err, r.short())
	if code == 200 {
		code, r, err = o.apply("fz", "", put("wrap", "w1", map[string]any{"a": 1, "b": 2, "c": 3}))
		ob, _ := o.get("fz", "wrap", "w1")
		say("  an object of it: HTTP %d %v %s; fields read back %s", code, err, r.short(), fieldsOf(ob))
	}
	invariants(&ok, o, "after the targeted entries")

	// 3. Random concurrent changesets: puts with references, deletes, new kinds with
	// references, objects of new kinds, approvals applied after related changes, request IDs
	// retried, from three actors (two writers).
	actors := []*client{o, s.as(tok["second"]), s.as(tok["owner/agent-a"])}
	names := 12
	var kindsMade sync.Map
	type stat struct{ n atomic.Int64 }
	codes := sync.Map{}
	count := func(k string) {
		v, _ := codes.LoadOrStore(k, &stat{})
		v.(*stat).n.Add(1)
	}
	var approvals sync.Map // approval id -> tenant
	deadline := time.Now().Add(40 * time.Second)
	var wg sync.WaitGroup
	for w := 0; w < 12; w++ {
		wg.Add(1)
		go func(w int) {
			defer wg.Done()
			rnd := rand.New(rand.NewSource(int64(w) + time.Now().UnixNano()))
			c := actors[w%len(actors)]
			pick := func() string { return fmt.Sprintf("n%d", rnd.Intn(names)) }
			calls := func() []string {
				var out []string
				for i := rnd.Intn(3); i > 0; i-- {
					out = append(out, pick())
				}
				return out
			}
			for time.Now().Before(deadline) {
				var ch []chg
				for i := 1 + rnd.Intn(3); i > 0; i-- {
					switch rnd.Intn(10) {
					case 0, 1, 2, 3:
						ch = append(ch, wl(pick(), calls()...))
					case 4, 5:
						ch = append(ch, del("workload", pick()))
					case 6:
						k := fmt.Sprintf("k%d", rnd.Intn(6))
						ch = append(ch, put("kind", k, map[string]any{"class": "declared", "fields": []map[string]any{
							{"name": "to", "type": map[string]any{"base": "ref", "ref": "workload"}, "effect": "live"},
							{"name": "peers", "type": map[string]any{"base": "list", "elem": map[string]any{"base": "ref", "ref": k}}, "effect": "live"},
							{"name": "byname", "type": map[string]any{"base": "map", "elem": map[string]any{"base": "ref", "ref": "workload"}}, "effect": "live"}}}))
						kindsMade.Store(k, true)
					default:
						k := fmt.Sprintf("k%d", rnd.Intn(6))
						ch = append(ch, put(k, fmt.Sprintf("o%d", rnd.Intn(names)), map[string]any{
							"to": pick(), "peers": []string{fmt.Sprintf("o%d", rnd.Intn(names))}, "byname": map[string]string{"x": pick(), "y": pick()}}))
					}
				}
				id := newID()
				var code int
				var r result
				var err error
				switch rnd.Intn(8) {
				case 0:
					code, r, err = c.approve("fz", "", ch...)
					if code == 200 {
						approvals.Store(r.Approval, true)
					}
					count(fmt.Sprintf("approve %d %s", code, r.codes()))
					continue
				case 1:
					var ap string
					approvals.Range(func(k, _ any) bool { ap = k.(string); return rnd.Intn(3) != 0 })
					if ap != "" {
						code, r, err = c.applyApproval("fz", id, ap)
						count(fmt.Sprintf("apply-approval %d %s", code, r.codes()))
						continue
					}
				}
				code, r, err = c.apply("fz", id, ch...)
				if err != nil {
					count("transport " + err.Error())
					continue
				}
				count(fmt.Sprintf("apply %d %s", code, r.codes()))
				if code == 500 {
					say("500: %s", r.short())
				}
				if code == 200 && rnd.Intn(4) == 0 { // a retry with the same ID replays
					code2, r2, _ := c.apply("fz", id, ch...)
					if code2 != 200 || (!r.Unchanged && (!r2.Replayed || r2.Changeset != r.Changeset)) {
						broke(&ok, "retry of %s: %d %s, first %s", id, code2, r2.short(), r.short())
					}
				}
			}
		}(w)
	}
	wg.Wait()
	codes.Range(func(k, v any) bool { say("  %-40s %d", k, v.(*stat).n.Load()); return true })
	invariants(&ok, o, "after 40 s of random concurrent changesets")
	if !s.alive() {
		broke(&ok, "the server died: %s", tail(s.errLog, 5))
	}
	return ok
}

func fieldsOf(o object) string {
	out := ""
	for _, f := range o.Fields {
		out += fmt.Sprintf("%s=%s ", f.Name, f.Value)
	}
	return out
}
