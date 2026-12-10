package conformance

import (
	"fmt"
	"os"
	"os/exec"
	"slices"
	"sort"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// usageKey names one usage row.
type usageKey struct {
	tenant ident.ID
	share  string
	actor  ident.ID
}

// usageTenants are the tenants whose rows the check reads: the root, the tenant below it that
// the check writes in, and the zero identity, which no entry may be charged to.
func (r *run) usageTenants(kid ident.ID) []ident.ID {
	return []ident.ID{r.root, kid, {}}
}

// usageRows reads every usage row of the given tenants, as text (the index usage counts from,
// then one item per row) and by key.
func (r *run) usageRows(tenants []ident.ID) (string, map[usageKey]store.UsageRow, store.Usage, error) {
	v, err := r.s.Read(r.ctx, store.DefaultBudget)
	if err != nil {
		return "", nil, store.Usage{}, err
	}
	defer v.Close()
	rows := map[usageKey]store.UsageRow{}
	var w strings.Builder
	var first store.Usage
	for i, t := range tenants {
		u, err := v.Usage(t)
		if err != nil {
			return "", nil, first, err
		}
		if i == 0 {
			first = u
			fmt.Fprintf(&w, "from %s;", u.From)
		}
		for _, x := range u.Rows {
			rows[usageKey{x.Tenant, x.Share, x.Actor}] = x
			fmt.Fprintf(&w, " %s %s %s %d %d;", x.Tenant, x.Share, x.Actor, x.Entries, x.Bytes)
		}
	}
	lv, err := levelText(v, tenants) // budget.go
	if err != nil {
		return "", nil, first, err
	}
	w.WriteString(lv)
	return w.String(), rows, first, nil
}

// usageMoved checks that the rows moved from a to b by exactly want, row by row, and that no
// other row moved, appeared or went: a charge falls on one tenant, one actor and one share.
func usageMoved(what string, a, b map[usageKey]store.UsageRow, want map[usageKey][2]int64) error {
	keys := map[usageKey]bool{}
	for k := range a {
		keys[k] = true
	}
	for k := range b {
		keys[k] = true
	}
	for k := range want {
		keys[k] = true
	}
	var bad []string
	for k := range keys {
		was, okA := a[k]
		now, okB := b[k]
		if okA && !okB {
			bad = append(bad, fmt.Sprintf("the row %s %s %s is gone", k.tenant, k.share, k.actor))
			continue
		}
		de, db := now.Entries-was.Entries, now.Bytes-was.Bytes
		if w := want[k]; de != w[0] || db != w[1] {
			bad = append(bad, fmt.Sprintf("tenant %s, %s, actor %s moved by %d entries and %d bytes, want %d and %d", k.tenant, k.share, k.actor, de, db, w[0], w[1]))
		}
	}
	if len(bad) > 0 {
		sort.Strings(bad)
		return fail("usage", "%s: %s", what, strings.Join(bad, "; "))
	}
	return nil
}

// 12. usage: what each entry is charged, to whom, and that replay and a rebuild reach the same
// rows. The check writes in the root and in a tenant below it, and reads every row of both
// (and of the zero identity) after each entry, comparing them with what the entry gives by the
// plan's rule, written here apart from the store's: a changeset to its tenant under its writer,
// in changes; a decision to its tenant, or the root when it names none, under its controller,
// in decisions; a failed entry to no one. The store does not check that a changeset's tenant
// exists, so the tenant below the root is an identity only; admission checks that.
func (r *run) usage() error {
	kid := ident.New()
	tenants := r.usageTenants(kid)
	_, rows, u0, err := r.usageRows(tenants)
	if err != nil {
		return err
	}
	if st := r.s.Status(); u0.From.I != st.BootstrapIndex || u0.From.I == 0 {
		return fail("usage", "usage counts from index %s on a fresh store, want the bootstrap's, %d", u0.From, st.BootstrapIndex)
	}
	// step commits e (failing with verdict if one is given), then checks that exactly the
	// row k moved, by one entry and e's payload's length plus 1 KiB, or nothing for a failure.
	// Commit stamped e's times before encoding it, so encoding e again gives the payload.
	step := func(what string, e *entry.Entry, verdict string, k usageKey) error {
		if _, err := r.commit(e, verdict); err != nil {
			return err
		}
		want := map[usageKey][2]int64{}
		if verdict == "" {
			p, err := entry.Encode(e)
			if err != nil {
				return err
			}
			want[k] = [2]int64{1, int64(len(p)) + store.ChargeFixed}
		}
		_, now, _, err := r.usageRows(tenants)
		if err != nil {
			return err
		}
		if err := usageMoved(what, rows, now, want); err != nil {
			return err
		}
		rows = now
		return nil
	}
	// A changeset in the tenant below the root: its row only, not the root's.
	id := ident.New()
	e := r.insert(id, "usage-0", 1)
	e.Changeset.Tenant = kid
	if err := step("a changeset in a tenant below the root", e, "", usageKey{kid, store.ShareChanges, r.writer}); err != nil {
		return err
	}
	// A failed entry is rolled back with its charge.
	e = r.insert(id, "usage-again", 2)
	e.Changeset.Tenant = kid
	if err := step("a failed entry", e, store.VerdictIdentity, usageKey{}); err != nil {
		return err
	}
	// A decision in the tenant below the root: its decisions share, under its controller.
	e = r.update(id, r.revs[id], 3)
	e.Type, e.Changeset = entry.DecisionT, nil
	e.Decision = &entry.Decision{ID: ident.New(), Tenant: kid, Target: id, Controller: r.writer, Reason: "conformance: usage"}
	if err := step("a decision in a tenant below the root", e, "", usageKey{kid, store.ShareDecisions, r.writer}); err != nil {
		return err
	}
	// A changeset in the root.
	if err := step("a changeset in the root", r.insert(ident.New(), "usage-1", 4), "", usageKey{r.root, store.ShareChanges, r.writer}); err != nil {
		return err
	}
	// A decision that names no tenant, as a node_session decision does: the root's.
	e = r.update(id, r.revs[id], 5)
	e.Type, e.Changeset = entry.DecisionT, nil
	e.Decision = &entry.Decision{ID: ident.New(), Target: id, Controller: r.writer, Reason: "conformance: usage, no tenant"}
	if err := step("a decision that names no tenant", e, "", usageKey{r.root, store.ShareDecisions, r.writer}); err != nil {
		return err
	}
	// The write budget's level, after each entry (budget.go), by a writer that is not the
	// release's actor.
	w2 := ident.New()
	if err := r.usageLevels(kid, w2); err != nil {
		return err
	}
	text, _, _, err := r.usageRows(tenants)
	if err != nil {
		return err
	}
	// Replay.
	if err := r.close(); err != nil {
		return err
	}
	if err := r.open(); err != nil {
		return err
	}
	if got, _, _, err := r.usageRows(tenants); err != nil {
		return err
	} else if got != text {
		return fail("usage", "before Close: %s; after Open: %s", text, got)
	}
	// A rebuild: a child commits past a snapshot and exits without Close.
	if err := r.close(); err != nil {
		return err
	}
	if err := os.WriteFile(r.dir+".usage", []byte(fmt.Sprintln(r.kr, r.root, r.writer, kid, w2)), 0o600); err != nil {
		return err
	}
	defer os.Remove(r.dir + ".usage")
	cmd := exec.CommandContext(r.ctx, r.child[0], append(slices.Clone(r.child[1:]), r.dir)...)
	cmd.Stderr = os.Stderr
	out, err := cmd.Output()
	if err != nil {
		return fmt.Errorf("the usage child: %v", err)
	}
	want := strings.TrimSpace(string(out))
	if want == text {
		return fail("usage", "the child's commits charged nothing: %s", want)
	}
	if err := r.open(); err != nil {
		return err
	}
	if rb := figure(r.s.Status(), "rebuilt_from"); rb == "" || rb == "0" {
		return fail("usage", "the store did not rebuild (rebuilt_from %q)", rb)
	}
	if got, _, _, err := r.usageRows(tenants); err != nil {
		return err
	} else if got != want {
		return fail("usage", "the child read %s; the rebuilt store reads %s", want, got)
	}
	return nil
}

// usageChild opens the store, commits two entries, takes a snapshot, commits two more, half
// of them in the tenant below the root by a writer its level is charged for, and prints the
// usage rows and the levels. The caller exits without Close, so the parent's Open rebuilds
// from the snapshot and the log after it.
func usageChild(r *run) (string, error) {
	f, err := os.ReadFile(r.dir + ".usage")
	if err != nil {
		return "", err
	}
	hdr := strings.Fields(string(f))
	if len(hdr) != 5 {
		return "", fmt.Errorf("%s.usage: want kind revision, root, writer, a tenant and a second writer", r.dir)
	}
	var kid, w2 ident.ID
	for k, dst := range []*ident.ID{&r.kr, &r.root, &r.writer, &kid, &w2} {
		if *dst, err = ident.Parse(hdr[k]); err != nil {
			return "", err
		}
	}
	if err := r.open(); err != nil {
		return "", err
	}
	for i := range 4 {
		if i == 2 {
			if _, err := r.s.Snapshot(r.ctx); err != nil {
				return "", err
			}
		}
		e := r.insert(ident.New(), fmt.Sprintf("usage-child-%d", i), int64(i))
		if i%2 == 1 {
			e.Changeset.Tenant, e.Changeset.Writer, e.Rows[0].Writer = kid, w2, w2
		}
		if _, err := r.commit(e, ""); err != nil {
			return "", err
		}
	}
	text, _, _, err := r.usageRows(r.usageTenants(kid))
	return text, err
}
