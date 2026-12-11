package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"go.etcd.io/raft/v3/raftpb"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/store/raftlog"
)

const debugBudgetsUsage = "debug budgets --dir D"

// debugBudgets checks the write budgets' invariants from the kept log (plans/write-budgets.md,
// slices 2 and 3), offline: it never writes, and runs on a stopped member's directory or a
// copy.
//
// It reads every entry from the bootstrap to the last one the database applied, skips those
// the applier recorded as failed (rolled back: no charge, no level), and runs the one rule
// (store.StepLevels) with each entry's own running time, over the tenant tree the log builds.
// It checks:
//   - no refusable entry was committed while the changes level it was charged to, at its
//     running time, was at or below zero;
//   - no never-refused entry was committed while the allowance it was charged to was;
//   - the levels it reaches, both shares, equal the store's own rows;
//   - each entry's running time equals the one the store logged for its index.
//
// It prints, for each tenant that had a budget, the largest amount by which its refusable
// charges over any span of running time passed its own rate times the span, against the bound
// the rule gives: the capacity plus the largest refusable entry; the same for the never-refused
// charges to its allowance, at its budget; and, for each top (a budgeted tenant with none
// above it), the same for the refusable charges to every level in its subtree, at the top's
// budget, against ten minutes of it plus one entry for each level charged. It exits 1 on any
// violation.
func debugBudgets(args []string) int {
	fs := flag.NewFlagSet("debug budgets", flag.ContinueOnError)
	dir := fs.String("dir", "", "the member's directory: its log and its database")
	if err := fs.Parse(args); err != nil || *dir == "" || fs.NArg() > 0 {
		fmt.Fprintln(os.Stderr, "usage: nextgen "+debugBudgetsUsage)
		return exitError
	}
	bad, err := checkBudgets(*dir)
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen debug budgets:", err)
		return exitError
	}
	if bad > 0 {
		fmt.Printf("budgets violated: %d\n", bad)
		return exitError
	}
	fmt.Println("budgets ok: no violation")
	return exitOK
}

// span is one level's charges at one rate, for the largest burst over the rate.
type span struct {
	rate     int64
	best     int64 // max over earlier i of R*t_i - S_{i-1}, in units
	sum      int64 // S_j, in units
	excess   int64 // the largest S_j - S_{i-1} - R*(t_j - t_i), in units
	maxEntry int64 // the largest charge, in bytes
	started  bool
	levels   map[ident.ID]bool // the levels charged, for a top's subtree
}

type tenantCheck struct {
	name      string
	charged   int // refusable entries charged to its level
	always    int // never-refused entries charged to its level
	refBytes  int64
	alwBytes  int64
	firstRun  int64 // running time of the first refusable entry charged
	lastRun   int64 // and of the last
	lowest    int64
	hasLowest bool
	sp        span
	worst     span // the span with the largest excess
	// The allowance: never-refused entries charged to it, at the tenant's budget.
	allowed   int
	allowLow  int64
	allowSp   span
	allowWst  span
	subtree   int   // refusable entries charged to its subtree's levels, while it was a top
	subBytes  int64 // and their bytes
	topSp     span
	topWorst  span
	wasTop    bool
	topCharge bool
}

type levelKey struct {
	t     ident.ID
	share string
}

func checkBudgets(dir string) (int, error) {
	db, err := store.ReadFile(filepath.Join(dir, "state.db"))
	if err != nil {
		return 0, err
	}
	defer db.Close()
	var rootB []byte
	var boot int64
	if err := db.QueryRow(`SELECT root, bootstrap_index FROM store_info WHERE id = 1`).Scan(&rootB, &boot); err != nil {
		return 0, fmt.Errorf("store_info: %w", err)
	}
	root := ident.ID(rootB)
	var relB []byte
	if err := db.QueryRow(`SELECT release FROM store_budget_from WHERE id = 1`).Scan(&relB); err != nil {
		return 0, fmt.Errorf("this store keeps no write budgets (made before release 5?): %w", err)
	}
	release := ident.ID(relB)
	var last int64
	if err := db.QueryRow(`SELECT coalesce(max(idx), 0) FROM store_log`).Scan(&last); err != nil {
		return 0, err
	}
	logged := map[int64]int64{} // idx -> running, the applied entries
	if err := eachRow(db, `SELECT idx, running FROM store_log`, func(scan func(...any) error) error {
		var i, r int64
		if err := scan(&i, &r); err != nil {
			return err
		}
		logged[i] = r
		return nil
	}); err != nil {
		return 0, err
	}
	failed := map[int64]bool{}
	if err := eachRow(db, `SELECT idx FROM store_failed_entries`, func(scan func(...any) error) error {
		var i int64
		if err := scan(&i); err != nil {
			return err
		}
		failed[i] = true
		return nil
	}); err != nil {
		return 0, err
	}
	krs := map[ident.ID]kinds.KindRev{}
	if err := eachRow(db, `SELECT def FROM store_kind_revs`, func(scan func(...any) error) error {
		var def string
		if err := scan(&def); err != nil {
			return err
		}
		var kr kinds.KindRev
		if err := json.Unmarshal([]byte(def), &kr); err != nil {
			return err
		}
		krs[kr.ID] = kr
		return nil
	}); err != nil {
		return 0, err
	}
	kindOf := func(id ident.ID) (kinds.KindRev, error) {
		if kr, ok := krs[id]; ok {
			return kr, nil
		}
		return kinds.KindRev{}, fmt.Errorf("kind revision %s: not in the store", id)
	}

	ents, err := raftlog.Read(dir, uint64(boot), uint64(last))
	if err != nil {
		return 0, err
	}
	if len(ents) == 0 || ents[0].GetIndex() != uint64(boot) {
		return 0, fmt.Errorf("the kept log does not reach the bootstrap at index %d: the check starts there", boot)
	}

	levels := map[levelKey]store.Level{}
	parents := map[ident.ID]ident.ID{root: root}
	checks := map[ident.ID]*tenantCheck{}
	get := func(t ident.ID) *tenantCheck {
		c := checks[t]
		if c == nil {
			c = &tenantCheck{name: t.String()}
			checks[t] = c
		}
		return c
	}
	get(root).name = kinds.RootTenant
	tree := store.LevelTree{
		Level: func(t ident.ID, share string) (store.Level, bool, error) {
			l, ok := levels[levelKey{t, share}]
			return l, ok, nil
		},
		Parent: func(t ident.ID) (ident.ID, error) {
			if p, ok := parents[t]; ok {
				return p, nil
			}
			return ident.ID{}, fmt.Errorf("tenant %s: not made in the kept log", t)
		},
		Budgeted: func() ([]store.Level, error) {
			var out []store.Level
			for k, l := range levels {
				if k.share == store.ShareChanges {
					out = append(out, l)
				}
			}
			return out, nil
		},
	}
	// topOf is the highest tenant at or above t with a changes level: its top.
	topOf := func(t ident.ID) ident.ID {
		top := t
		for i := 0; i <= store.MaxTenantDepth+1; i++ {
			if _, ok := levels[levelKey{t, store.ShareChanges}]; ok {
				top = t
			}
			p, ok := parents[t]
			if !ok || p == t {
				break
			}
			t = p
		}
		return top
	}
	budgetOf := func(t ident.ID) int64 {
		if a, ok := levels[levelKey{t, store.ShareAllowance}]; ok {
			return a.Rate
		}
		return levels[levelKey{t, store.ShareChanges}].Rate
	}
	bad, applied, skipped := 0, 0, 0
	violate := func(format string, a ...any) {
		bad++
		if bad <= 20 {
			fmt.Printf("violation: "+format+"\n", a...)
		}
	}
	for _, re := range ents {
		i := int64(re.GetIndex())
		d := re.GetData()
		if re.GetType() != raftpb.EntryNormal || len(d) <= 17 || d[0] != 1 {
			continue
		}
		run, ok := logged[i]
		if !ok {
			if !failed[i] {
				violate("index %d: an entry the store neither logged nor recorded as failed", i)
			}
			skipped++
			continue
		}
		payload := d[17:]
		e, err := entry.Decode(payload)
		if err != nil {
			return bad, fmt.Errorf("index %d: %w", i, err)
		}
		applied++
		if e.Running != run {
			violate("index %d: the entry's running time %d is not the store's %d", i, e.Running, run)
		}
		for _, kr := range e.KindRevs {
			if _, ok := krs[kr.ID]; !ok {
				krs[kr.ID] = kr
			}
		}
		if e.Type == entry.Bootstrap && len(e.Rows) > 0 && e.Rows[0].Writer != release {
			violate("index %d: the bootstrap's first writer %s is not the store's release actor %s", i, e.Rows[0].Writer, release)
		}
		// The entry's tenants first: the applier moves the levels after the entry's rows.
		for _, r := range e.Rows {
			if r.Op == entry.Insert {
				if kr, err := kindOf(r.KindRev); err == nil && kr.Name == "tenant" && kr.Tenant == root {
					if r.ID != root {
						get(r.ID).name = r.Name
						parents[r.ID] = r.Tenant
					}
				}
			}
		}
		st, err := store.StepLevels(e, len(payload), root, release, kindOf, tree)
		if err != nil {
			return bad, fmt.Errorf("index %d: %w", i, err)
		}
		if st.Charged {
			c := get(st.Tenant)
			if st.Refusable {
				if !c.hasLowest || st.Before < c.lowest {
					c.lowest, c.hasLowest = st.Before, true
				}
				c.charged++
				c.refBytes += st.Charge
				if c.charged == 1 {
					c.firstRun = e.Running
				}
				c.lastRun = e.Running
				if st.Before <= 0 {
					violate("index %d: a refusable entry was committed for tenant %s at level %d bytes (running %d ms)", i, c.name, store.Bytes(st.Before), e.Running)
				}
				c.sp.add(st.After.Rate, e.Running, st.Charge)
				if c.sp.excess > c.worst.excess || !c.worst.started {
					c.worst = c.sp
				}
				// The subtree's bound, at its top's budget.
				top := get(topOf(st.Tenant))
				top.wasTop, top.topCharge = true, true
				top.subtree++
				top.subBytes += st.Charge
				top.topSp.add(budgetOf(topOf(st.Tenant)), e.Running, st.Charge)
				if top.topSp.levels == nil {
					top.topSp.levels = map[ident.ID]bool{}
				}
				top.topSp.levels[st.Tenant] = true
				if top.topSp.excess > top.topWorst.excess || !top.topWorst.started {
					top.topWorst = top.topSp
					top.topWorst.levels = map[ident.ID]bool{}
					for k := range top.topSp.levels {
						top.topWorst.levels[k] = true
					}
				}
			} else {
				c.always++
				c.alwBytes += st.Charge
			}
			if st.Allowed {
				c.allowed++
				if c.allowed == 1 || st.AllowBefore < c.allowLow {
					c.allowLow = st.AllowBefore
				}
				if st.AllowBefore <= 0 {
					violate("index %d: an entry never refused for a spent level was committed for tenant %s at allowance %d bytes (running %d ms)", i, c.name, store.Bytes(st.AllowBefore), e.Running)
				}
				c.allowSp.add(st.AllowAfter.Rate, e.Running, st.Charge)
				if c.allowSp.excess > c.allowWst.excess || !c.allowWst.started {
					c.allowWst = c.allowSp
				}
			}
		}
		// The charge writes the first one or two changes; any more are a change of budgets.
		charges := 0
		if st.Charged {
			charges = 1
			if st.Allowed {
				charges = 2
			}
		}
		budgets := len(st.Changes) > charges
		for _, ch := range st.Changes {
			k := levelKey{ch.Level.Tenant, ch.Share}
			c := get(ch.Level.Tenant)
			if ch.Remove {
				delete(levels, k)
			} else {
				levels[k] = ch.Level
			}
			switch {
			case ch.Share == store.ShareChanges && (ch.Remove || ch.Level.Rate != c.sp.rate):
				c.sp = span{}
			case ch.Share == store.ShareAllowance && (ch.Remove || ch.Level.Rate != c.allowSp.rate):
				c.allowSp = span{}
			}
		}
		if budgets {
			// A change of budgets may make a tenant a top, or one no longer: a top's span
			// starts again whenever the tops change. Its rate check resets one whose budget
			// changed.
			for t, c := range checks {
				if c.topSp.started && (topOf(t) != t || budgetOf(t) != c.topSp.rate) {
					c.topSp = span{}
				}
			}
		}
	}

	// The store's rows against the levels the rule reached.
	rows := map[levelKey]store.Level{}
	if err := eachRow(db, `SELECT tenant, share, rate, level, running FROM store_budget`, func(scan func(...any) error) error {
		var t []byte
		var share string
		var l store.Level
		if err := scan(&t, &share, &l.Rate, &l.Level, &l.Running); err != nil {
			return err
		}
		l.Tenant = ident.ID(t)
		rows[levelKey{l.Tenant, share}] = l
		return nil
	}); err != nil {
		return bad, err
	}
	for k, l := range levels {
		if r, ok := rows[k]; !ok || r != l {
			violate("tenant %s, %s: the rule reaches rate %d, level %d, running %d; the store holds %+v (present %v)", get(k.t).name, k.share, l.Rate, l.Level, l.Running, r, ok)
		}
	}
	for k := range rows {
		if _, ok := levels[k]; !ok {
			violate("tenant %s, %s: the store holds a level the rule does not reach", get(k.t).name, k.share)
		}
	}
	path := func(t ident.ID) string {
		var names []string
		for i := 0; i <= store.MaxTenantDepth+1; i++ {
			names = append(names, get(t).name)
			p, ok := parents[t]
			if !ok || p == t {
				break
			}
			t = p
		}
		for a, b := 0, len(names)-1; a < b; a, b = a+1, b-1 {
			names[a], names[b] = names[b], names[a]
		}
		return strings.Join(names, "/")
	}

	fmt.Printf("log indexes %d..%d: %d entries applied and checked, %d failed and skipped (rolled back, no charge)\n",
		boot, last, applied, skipped)
	var ids []ident.ID
	for t, c := range checks {
		if c.charged+c.always > 0 || levels[levelKey{t, store.ShareChanges}].Rate > 0 || c.wasTop {
			ids = append(ids, t)
		}
	}
	sort.Slice(ids, func(i, j int) bool { return checks[ids[i]].name < checks[ids[j]].name })
	for _, t := range ids {
		c := checks[t]
		fmt.Printf("tenant %s (%s):", c.name, t)
		if l, ok := levels[levelKey{t, store.ShareChanges}]; ok {
			fmt.Printf(" rate %d bytes a minute; level %d bytes at running %d ms, as the store holds it\n", l.Rate, store.Bytes(l.Level), l.Running)
		} else {
			fmt.Printf(" no budget now\n")
		}
		fmt.Printf("  charged to its level: %d refusable entries, %d bytes, from running %d to %d ms; %d never refused, %d bytes\n",
			c.charged, c.refBytes, c.firstRun, c.lastRun, c.always, c.alwBytes)
		if c.hasLowest {
			fmt.Printf("  the lowest level a refusable entry was admitted at: %d bytes (each must be above zero)\n", store.Bytes(c.lowest))
		}
		if w := c.worst; w.started {
			capB := store.BudgetMinutes * max(w.rate, 0)
			fmt.Printf("  the largest burst of refusable charges over the rate times its span: %d bytes; the bound, the capacity %d plus the largest refusable entry %d: %d bytes\n",
				store.Bytes(w.excess), capB, w.maxEntry, capB+w.maxEntry)
			if store.Bytes(w.excess) > capB+w.maxEntry {
				violate("tenant %s: a burst of %d bytes over the rate passes the bound of %d", c.name, store.Bytes(w.excess), capB+w.maxEntry)
			}
		}
		if a, ok := levels[levelKey{t, store.ShareAllowance}]; ok {
			fmt.Printf("  allowance: budget %d bytes a minute; level %d bytes at running %d ms, as the store holds it\n", a.Rate, store.Bytes(a.Level), a.Running)
		}
		if c.allowed > 0 {
			fmt.Printf("  never refused and charged to its allowance: %d entries; the lowest allowance one was admitted at: %d bytes (each must be above zero)\n",
				c.allowed, store.Bytes(c.allowLow))
		}
		if w := c.allowWst; w.started {
			capB := store.BudgetMinutes * w.rate
			fmt.Printf("  the largest burst of never-refused charges over its budget times its span: %d bytes; the bound, ten minutes of its budget %d plus the largest such entry %d: %d bytes\n",
				store.Bytes(w.excess), capB, w.maxEntry, capB+w.maxEntry)
			if store.Bytes(w.excess) > capB+w.maxEntry {
				violate("tenant %s: a burst of %d never-refused bytes over its budget passes the bound of %d", c.name, store.Bytes(w.excess), capB+w.maxEntry)
			}
		}
		if w := c.topWorst; c.wasTop && w.started {
			capB := store.BudgetMinutes * w.rate
			n := int64(len(w.levels))
			fmt.Printf("  as a top, %s and every tenant below it: %d refusable entries, %d bytes; the largest burst over its budget %d bytes a minute times its span: %d bytes; the bound, ten minutes of the budget %d plus one entry of %d for each of the %d levels charged: %d bytes\n",
				path(t), c.subtree, c.subBytes, w.rate, store.Bytes(w.excess), capB, w.maxEntry, n, capB+n*w.maxEntry)
			if store.Bytes(w.excess) > capB+n*w.maxEntry {
				violate("tenant %s: its subtree's burst of %d bytes over its budget passes the bound of %d", path(t), store.Bytes(w.excess), capB+n*w.maxEntry)
			}
		}
	}
	return bad, nil
}

// add takes one charge at running time t into the largest-burst scan: the largest
// S_j - S_{i-1} - R (t_j - t_i) over i <= j, in O(1) a charge.
func (s *span) add(rate, t, charge int64) {
	if !s.started || s.rate != rate {
		*s = span{rate: rate, started: true}
		s.best = rate * t
	} else {
		s.best = max(s.best, rate*t-s.sum)
	}
	s.sum += charge * store.LevelUnit
	s.excess = max(s.excess, s.sum+s.best-rate*t)
	s.maxEntry = max(s.maxEntry, charge)
}

// eachRow runs f on each row of q against a read-only database file.
func eachRow(db *store.FileReader, q string, f func(scan func(...any) error) error) error {
	rows, err := db.Query(q)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		if err := f(rows.Scan); err != nil {
			return err
		}
	}
	return rows.Err()
}
