package main

import (
	"fmt"
	"time"
)

// attackBudget (attack 8): admission reads through one view with a row budget (10,000 rows,
// 2 s). References are whole-value lists with no length limit, so one object can hold more
// waiting references to a name than the budget lets admission read. Does that refuse cleanly,
// and can one writer use it to stop another creating a name?
func attackBudget() bool {
	ok := true
	tf, tok := makeTokens("budget", "owner", "second")
	s := newServer("budget", tf, nil)
	s.start()
	defer s.stop()
	o, sc := s.as(tok["owner"]), s.as(tok["second"])
	o.tenant("bb", "root")
	for _, n := range []int{5000, 10001} {
		name := fmt.Sprintf("t%d", n)
		calls := make([]string, n)
		for i := range calls {
			calls[i] = name
		}
		t0 := time.Now()
		code, r, _ := sc.apply("bb", "", wl(fmt.Sprintf("trap%d", n), calls...))
		say("second puts trap%d with %d references to %s: HTTP %d %s in %v", n, n, name, code, firstLine(r.Error, r.short()), time.Since(t0).Round(time.Millisecond))
		t0 = time.Now()
		code, r, _ = o.apply("bb", "", wl(name))
		say("owner then puts %s: HTTP %d %s in %v", name, code, firstLine(r.Error, r.short()), time.Since(t0).Round(time.Millisecond))
		code, r, _ = o.apply("bb", "", wl(name))
		say("owner tries again: HTTP %d %s", code, firstLine(r.Error, r.short()))
		if n > 10000 && code != 200 {
			say("    NOTE: another writer's object stops owner creating %s", name)
		}
	}
	// The same for deletes: many dependencies on one object.
	o.must("bb", wl("dep"))
	calls := make([]string, 10001)
	for i := range calls {
		calls[i] = "dep"
	}
	code, r, _ := sc.apply("bb", "", wl("pins", calls...))
	say("second puts pins with 10,001 references to owner's dep: HTTP %d %s", code, firstLine(r.Error, r.short()))
	code, r, _ = o.apply("bb", "", del("workload", "dep"))
	say("owner deletes dep: HTTP %d %s", code, firstLine(r.Error, r.short()))
	t0 := time.Now()
	code, r, _ = o.apply("bb", "", wl("after"))
	say("an unrelated put afterwards: HTTP %d %s in %v", code, r.short(), time.Since(t0).Round(time.Millisecond))
	if !s.alive() {
		broke(&ok, "the server died: %s", tail(s.errLog, 5))
	}
	invariants(&ok, o, "after the budget attacks")
	return ok
}
