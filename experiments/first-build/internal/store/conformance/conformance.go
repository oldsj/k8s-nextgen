// Package conformance checks a store against the contract the rest of the system relies on,
// through store.Store and store.View only, on a fresh store. Each check comes from an
// invariant the stage scripts already show; a second engine has to pass the same checks.
//
//  1. verdicts: three crafted commits each fail with their own verdict and change nothing else.
//  2. replay: the digest after Close and Open equals the digest before.
//  3. rebuild: a child process commits past a snapshot and exits without Close; Open
//     rebuilds to the same digest.
//  4. subscribe: from revision R each later commit arrives once, in order; below the first
//     index after a compaction, Subscribe returns ErrCompacted, never a gap.
//  5. history: AsOf at index i gives the digest taken after commit i; History lists each
//     revision once, in order.
//  6. times: the commit and running times never decrease, and the chain at the last index
//     survives a restart and a compaction.
//  7. pools: with the API's four readers held, a server read opens within 100 ms, and a fifth
//     API read fails in 1.0 to 2.0 s with "API readers are in use".
//  8. nested: a second read on a goroutine that holds a view fails within 50 ms with
//     store.ErrNestedRead, naming both call sites. It writes one line to the file
//     NEXTGEN_READ_CHECK names, by design.
//  9. refhistory: entries with reference sets and resolves, then a child process killed at
//     the crash point apply-rows inside an entry with reference sets; after Open, each
//     object's newest reference history (RefsFromAt at the applied index) equals its current
//     references (RefsFrom), and an earlier index shows the references it had then.
//  10. records: a list of records with two reference sub-fields, written, reordered, changed
//     and emptied, its sets made as admission makes them (plans/typed-references.md,
//     decision 14); after each write RefsFromAt at the newest index equals RefsFrom, and each
//     earlier index shows that write's set, by sub-field identity and record index.
//  11. retirement: a retiring object's references are counted until its tombstone, and a
//     tombstone is written only when no dependency reference resolves to the object
//     (plans/controllers.md, slice 1). A retire entry leaves the object's references as they
//     were; a tombstone of an object still referred to fails with the verdict held and
//     changes nothing; a tombstone empties the object's references, the newest reference
//     history equals them and the index before shows them; one entry that retires and
//     tombstones an object applies, and replays to the same digest.
//  12. usage: every applied entry is charged once, to one tenant, actor and share, its
//     payload's length plus 1 KiB, in the entry's transaction (plans/write-budgets.md, slice
//     1). A changeset and a decision each move one row by exactly their charge; a failed
//     entry moves nothing; usage counts from the bootstrap on a fresh store; Close and Open,
//     and a child that commits past a snapshot and exits without Close, reach the same rows.
//     The digest does not cover usage: the history check compares digests as of an index,
//     and usage keeps no history. This check compares the rows themselves.
//  13. budget: the running times of the newest and of the nth newest decision one controller
//     made about one target, which a decision budget is computed from (budget.go).
//
// The digest is a SHA-256 over every object's identity, kind revision, revision, writer and
// fields, in identity order.
package conformance

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"slices"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

const field kinds.FieldID = 1

// Failure is the first difference a check found.
type Failure struct {
	Check string
	What  string
}

func (f *Failure) Error() string { return f.Check + ": " + f.What }

func fail(check, format string, a ...any) error {
	return &Failure{check, fmt.Sprintf(format, a...)}
}

// run is one conformance run's state.
type run struct {
	dir    string
	child  []string // the command that runs Child
	out    io.Writer
	ctx    context.Context
	s      store.Store
	root   ident.ID
	writer ident.ID
	kr     ident.ID
	ids    []ident.ID          // every object written, in creation order
	revs   map[ident.ID]uint64 // the parent's view of each object's revision
	after  map[uint64]string   // the digest after each commit, by log index
	times  [][2]int64          // (time, running) after each commit, in order
	names  map[ident.ID]string // object names
}

// Run runs the checks on a fresh store in dir, printing "ok NAME" for each. child is the
// command line that runs Child on a directory given as its last argument. It returns the
// first failure.
func Run(ctx context.Context, dir string, child []string, out io.Writer) error {
	if ents, err := os.ReadDir(dir); err == nil && len(ents) > 0 {
		return fmt.Errorf("conformance runs on a fresh store; %s is not empty", dir)
	}
	r := &run{dir: dir, child: child, out: out, ctx: ctx, revs: map[ident.ID]uint64{},
		after: map[uint64]string{}, names: map[ident.ID]string{}}
	if err := r.open(); err != nil {
		return err
	}
	defer func() {
		if r.s != nil {
			r.s.Close()
		}
	}()
	if err := r.setup(); err != nil {
		return err
	}
	for _, c := range []struct {
		name string
		f    func() error
	}{{"verdicts", r.verdicts}, {"replay", r.replay}, {"rebuild", r.rebuild}, {"subscribe", r.subscribe},
		{"history", r.history}, {"times", r.timesAndChain}, {"pools", r.pools}, {"nested", r.nested}, {"refhistory", r.refhistory},
		{"records", r.records}, {"retirement", r.retirement}, {"usage", r.usage}, {"budget", r.budget}} {
		if err := c.f(); err != nil {
			var f *Failure
			if !errors.As(err, &f) {
				err = &Failure{c.name, err.Error()}
			}
			return err
		}
		fmt.Fprintln(out, "ok", c.name)
	}
	return nil
}

func (r *run) open() error {
	s, err := store.Open(r.dir, store.Options{})
	if err != nil {
		return err
	}
	r.s = s
	deadline := time.Now().Add(30 * time.Second)
	for {
		st := s.Status()
		if st.Applied.I >= st.Last {
			return nil
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("the store applied %d of %d entries within 30 s", st.Applied.I, st.Last)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func (r *run) close() error {
	err := r.s.Close()
	r.s = nil
	return err
}

// setup bootstraps the store with the seed, adds one kind of its own, and writes four objects.
func (r *run) setup() error {
	seed := kinds.Seed(rev.First)
	r.root, r.writer = seed.Root, seed.Writer
	c, err := r.s.Commit(r.ctx, entry.FromSeed(seed))
	if err != nil || c.Failed != "" {
		return fmt.Errorf("the seed: %v %s", err, c.Failed)
	}
	kr := kinds.KindRev{ID: ident.New(), Kind: ident.New(), Name: "conformance", Tenant: r.root, N: 1,
		Class: kinds.Declared, Converges: "commit", NextField: 2,
		Fields: []kinds.Field{{ID: field, Name: "n", Type: kinds.Type{Base: "int"}, Effect: "live"}}}
	r.kr = kr.ID
	e := r.changeset()
	e.KindRevs = []kinds.KindRev{kr}
	if _, err := r.commit(e, ""); err != nil {
		return err
	}
	for i := range 4 {
		if _, err := r.commit(r.insert(ident.New(), fmt.Sprintf("obj-%d", i), int64(i)), ""); err != nil {
			return err
		}
	}
	// One decision that records its cause (plans/controllers.md, slice 2): the trigger, the
	// index read at and the declaration's revision are in the digest, so replay, rebuild and
	// history cover them.
	first := r.ids[len(r.ids)-4]
	at := rev.Index{Gen: rev.First, I: r.s.Status().Applied.I}
	e = r.update(first, r.revs[first], 100)
	e.Type, e.Changeset = entry.DecisionT, nil
	e.Decision = &entry.Decision{ID: ident.New(), Tenant: r.root, Target: first, Controller: r.writer,
		Reason:  "conformance: a decision that records its cause",
		Trigger: &entry.Trigger{Kind: entry.TriggerChange, Index: at, Row: first}, ReadAt: at, DeclRev: rev.Revision{Gen: rev.First, N: 1}}
	if _, err := r.commit(e, ""); err != nil {
		return err
	}
	return nil
}

func (r *run) changeset() *entry.Entry {
	return &entry.Entry{V: entry.Format, Gen: rev.First, Type: entry.ChangesetT,
		Changeset: &entry.Changeset{ID: ident.New(), Tenant: r.root, Writer: r.writer, Changes: 1}}
}

func (r *run) insert(id ident.ID, name string, n int64) *entry.Entry {
	e := r.changeset()
	e.Rows = []entry.Row{{Op: entry.Insert, KindRev: r.kr, ID: id, Tenant: r.root, Name: name,
		Rev: rev.Revision{Gen: rev.First, N: 1}, Writer: r.writer, Set: map[kinds.FieldID]kinds.Value{field: kinds.IntValue(n)}}}
	return e
}

func (r *run) update(id ident.ID, prev uint64, n int64) *entry.Entry {
	e := r.changeset()
	e.Rows = []entry.Row{{Op: entry.Update, KindRev: r.kr, ID: id, Tenant: r.root, Name: r.names[id],
		Rev: rev.Revision{Gen: rev.First, N: prev + 1}, Prev: rev.Revision{Gen: rev.First, N: prev}, Writer: r.writer,
		Set: map[kinds.FieldID]kinds.Value{field: kinds.IntValue(n)}}}
	return e
}

// commit commits e. want is the verdict it must fail with, or "" for success. It records
// the digest and the times after the commit, and the objects' revisions.
func (r *run) commit(e *entry.Entry, want string) (store.Committed, error) {
	c, err := r.s.Commit(r.ctx, e)
	if err != nil {
		return c, err
	}
	switch {
	case want == "" && c.Failed != "":
		return c, fmt.Errorf("entry %d failed: %s", c.Index.I, c.Failed)
	case want != "" && !strings.HasPrefix(c.Failed, want+": "):
		return c, fmt.Errorf("entry %d: want verdict %s, got %q", c.Index.I, want, c.Failed)
	}
	if c.Failed == "" {
		for _, row := range e.Rows {
			if row.Op == entry.Insert {
				r.ids = append(r.ids, row.ID)
				r.names[row.ID] = row.Name
			}
			r.revs[row.ID] = row.Rev.N
		}
	}
	d, err := r.digest(nil)
	if err != nil {
		return c, err
	}
	r.after[c.Index.I] = d
	v, err := r.s.Read(r.ctx, store.DefaultBudget)
	if err != nil {
		return c, err
	}
	t, run, err := v.Times()
	v.Close()
	if err != nil {
		return c, err
	}
	r.times = append(r.times, [2]int64{t, run})
	return c, nil
}

// digest is the SHA-256 over the objects in r.ids, in identity order: as they are now, or as
// of an index. An object that did not exist at that index is left out.
func (r *run) digest(at *rev.Index) (string, error) {
	ids := slices.Clone(r.ids)
	slices.SortFunc(ids, func(a, b ident.ID) int { return bytes.Compare(a[:], b[:]) })
	h := sha256.New()
	v, err := r.s.Read(r.ctx, store.DefaultBudget)
	if err != nil {
		return "", err
	}
	defer v.Close()
	for _, id := range ids {
		var o store.Object
		var err error
		if at == nil {
			o, err = v.ObjectByID(id)
		} else {
			o, err = v.AsOf(*at, id)
			if errors.Is(err, store.ErrNotFound) {
				continue
			}
		}
		if err != nil {
			return "", fmt.Errorf("object %s: %w", id, err)
		}
		fmt.Fprintf(h, "%s %s %d.%d %s", o.ID, o.KindRev, o.Rev.Gen, o.Rev.N, o.Writer)
		fids := make([]kinds.FieldID, 0, len(o.Fields))
		for f := range o.Fields {
			fids = append(fids, f)
		}
		slices.Sort(fids)
		for _, f := range fids {
			b, _ := json.Marshal(o.Fields[f])
			fmt.Fprintf(h, " %d=%s", f, b)
		}
		h.Write([]byte{'\n'})
	}
	// Each decision's cause, up to the index asked for.
	ds, err := v.Decisions(rev.Index{}, store.DecisionFilter{}, 0)
	if err != nil {
		return "", err
	}
	for _, d := range ds {
		if at != nil && d.Index.Compare(*at) > 0 {
			continue
		}
		t, _ := json.Marshal(d.Trigger)
		fmt.Fprintf(h, "decision %s at %s trigger %s read %s declaration %s\n", d.ID, d.Index, t, d.ReadAt, d.DeclRev)
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

func figure(st store.Status, name string) string {
	for _, f := range st.Figures {
		if f.Name == name {
			return fmt.Sprint(f.Value)
		}
	}
	return ""
}

// 1. Each crafted commit fails with its own verdict, and the digest does not move.
func (r *run) verdicts() error {
	before, err := r.digest(nil)
	if err != nil {
		return err
	}
	st0 := r.s.Status()
	a, b := r.ids[0], r.ids[1]
	if _, err := r.commit(r.update(a, r.revs[a]+5, 99), store.VerdictPrev); err != nil {
		return err
	}
	if _, err := r.commit(r.insert(a, "fresh-name", 99), store.VerdictIdentity); err != nil {
		return err
	}
	if _, err := r.commit(r.insert(ident.New(), r.names[b], 99), store.VerdictName); err != nil {
		return err
	}
	after, err := r.digest(nil)
	if err != nil {
		return err
	}
	if after != before {
		return fail("verdicts", "the digest moved from %s to %s", before, after)
	}
	st := r.s.Status()
	for _, v := range []string{store.VerdictPrev, store.VerdictIdentity, store.VerdictName} {
		if st.FailedBy[v] != st0.FailedBy[v]+1 {
			return fail("verdicts", "failed_%s is %d, want %d", v, st.FailedBy[v], st0.FailedBy[v]+1)
		}
	}
	if st.FailedBy[store.VerdictOther] != st0.FailedBy[store.VerdictOther] {
		return fail("verdicts", "failed_other moved to %d", st.FailedBy[store.VerdictOther])
	}
	return nil
}

// 2. Close and Open give the same digest and the same chain at the last index.
func (r *run) replay() error {
	if _, err := r.commit(r.update(r.ids[0], r.revs[r.ids[0]], 10), ""); err != nil {
		return err
	}
	before, err := r.digest(nil)
	if err != nil {
		return err
	}
	last := r.s.Status().Applied
	chain, err := r.s.Chain(last)
	if err != nil {
		return err
	}
	if err := r.close(); err != nil {
		return err
	}
	if err := r.open(); err != nil {
		return err
	}
	after, err := r.digest(nil)
	if err != nil {
		return err
	}
	if after != before {
		return fail("replay", "the digest was %s before Close, %s after Open", before, after)
	}
	if got, err := r.s.Chain(last); err != nil || got != chain {
		return fail("times", "the chain at index %d was %s before the restart, %s (%v) after", last.I, chain, got, err)
	}
	return nil
}

// 3. A child commits past a snapshot and exits without Close. Open rebuilds to its digest.
func (r *run) rebuild() error {
	if err := r.close(); err != nil {
		return err
	}
	idsFile := r.dir + ".ids"
	var w strings.Builder
	fmt.Fprintln(&w, r.kr, r.root, r.writer)
	for _, id := range r.ids {
		fmt.Fprintln(&w, id, r.revs[id], r.names[id])
	}
	if err := os.WriteFile(idsFile, []byte(w.String()), 0o600); err != nil {
		return err
	}
	cmd := exec.CommandContext(r.ctx, r.child[0], append(slices.Clone(r.child[1:]), r.dir)...)
	cmd.Stderr = os.Stderr
	out, err := cmd.Output()
	if err != nil {
		return fmt.Errorf("the child: %v", err)
	}
	want := strings.TrimSpace(string(out))
	if err := r.readIDs(idsFile); err != nil {
		return err
	}
	if err := r.open(); err != nil {
		return err
	}
	got, err := r.digest(nil)
	if err != nil {
		return err
	}
	if got != want {
		return fail("rebuild", "the child's digest was %s, the rebuilt store's %s", want, got)
	}
	if rb := figure(r.s.Status(), "rebuilt_from"); rb == "" || rb == "0" {
		return fail("rebuild", "the store did not rebuild (rebuilt_from %q)", rb)
	}
	return nil
}

func (r *run) readIDs(path string) error {
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	sc.Scan()
	r.ids = r.ids[:0]
	for sc.Scan() {
		f := strings.Fields(sc.Text())
		if len(f) != 3 {
			return fmt.Errorf("%s: %q: want identity, revision and name", path, sc.Text())
		}
		id, err := ident.Parse(f[0])
		if err != nil {
			return err
		}
		var n uint64
		if _, err := fmt.Sscan(f[1], &n); err != nil {
			return err
		}
		name := f[2]
		if _, ok := r.names[id]; !ok {
			r.names[id] = name
		}
		r.ids = append(r.ids, id)
		r.revs[id] = n
	}
	return sc.Err()
}

// Child is the rebuild check's other process: it opens the store in dir, commits past a
// snapshot, prints the digest and returns. The caller exits without closing the store. For
// the refhistory check (dir.refs exists) it commits one entry with reference sets instead,
// and the crash point the parent armed kills it inside that entry's apply.
func Child(ctx context.Context, dir string) (string, error) {
	r := &run{dir: dir, ctx: ctx, revs: map[ident.ID]uint64{},
		after: map[uint64]string{}, names: map[ident.ID]string{}}
	if _, err := os.Stat(dir + ".refs"); err == nil {
		return refChild(r)
	}
	if _, err := os.Stat(dir + ".usage"); err == nil {
		return usageChild(r)
	}
	f, err := os.ReadFile(dir + ".ids")
	if err != nil {
		return "", err
	}
	first, _, _ := strings.Cut(string(f), "\n")
	hdr := strings.Fields(first)
	if len(hdr) != 3 {
		return "", fmt.Errorf("%s.ids: the first line is %q", dir, first)
	}
	for k, dst := range []*ident.ID{&r.kr, &r.root, &r.writer} {
		if *dst, err = ident.Parse(hdr[k]); err != nil {
			return "", err
		}
	}
	if err := r.readIDs(dir + ".ids"); err != nil {
		return "", err
	}
	if err := r.open(); err != nil {
		return "", err
	}
	for i := range 3 {
		id := r.ids[i]
		if _, err := r.commit(r.update(id, r.revs[id], int64(100+i)), ""); err != nil {
			return "", err
		}
	}
	if _, err := r.s.Snapshot(ctx); err != nil {
		return "", err
	}
	for i := range 3 {
		if _, err := r.commit(r.insert(ident.New(), fmt.Sprintf("child-%d", i), int64(200+i)), ""); err != nil {
			return "", err
		}
	}
	id := r.ids[1]
	if _, err := r.commit(r.update(id, r.revs[id], 300), ""); err != nil {
		return "", err
	}
	var w strings.Builder
	fmt.Fprintln(&w, r.kr, r.root, r.writer)
	for _, id := range r.ids {
		fmt.Fprintln(&w, id, r.revs[id], r.names[id])
	}
	if err := os.WriteFile(dir+".ids", []byte(w.String()), 0o600); err != nil {
		return "", err
	}
	return r.digest(nil)
}

// 4. From R, each later commit arrives once, in order. Below the first index after a
// compaction, Subscribe returns ErrCompacted.
func (r *run) subscribe() error {
	from := r.s.Status().Applied
	ctx, cancel := context.WithCancel(r.ctx)
	defer cancel()
	ch, err := r.s.Subscribe(ctx, from, store.Filter{})
	if err != nil {
		return err
	}
	var want []uint64
	for i := range 6 {
		id := r.ids[i%len(r.ids)]
		c, err := r.commit(r.update(id, r.revs[id], int64(400+i)), "")
		if err != nil {
			return err
		}
		want = append(want, c.Index.I)
	}
	// A failed entry is not a change: it must not arrive.
	id := r.ids[0]
	if _, err := r.commit(r.update(id, r.revs[id]+7, 0), store.VerdictPrev); err != nil {
		return err
	}
	c, err := r.commit(r.update(id, r.revs[id], 500), "")
	if err != nil {
		return err
	}
	want = append(want, c.Index.I)
	var got []uint64
	timeout := time.After(10 * time.Second)
	for len(got) < len(want) {
		select {
		case c, ok := <-ch:
			if !ok {
				return fail("subscribe", "the stream closed after %v, want %v", got, want)
			}
			if c.Object.KindRev != r.kr {
				continue
			}
			got = append(got, c.Index.I)
		case <-timeout:
			return fail("subscribe", "within 10 s got %v, want %v", got, want)
		}
	}
	if !slices.Equal(got, want) {
		return fail("subscribe", "got indexes %v, want %v", got, want)
	}
	// Compaction.
	last := r.s.Status().Applied
	chainBefore, err := r.s.Chain(last)
	if err != nil {
		return err
	}
	if _, err := r.s.Snapshot(r.ctx); err != nil {
		return err
	}
	st := r.s.Status()
	if got, err := r.s.Chain(last); err != nil || got != chainBefore {
		return fail("times", "the chain at index %d was %s before the compaction, %s (%v) after", last.I, chainBefore, got, err)
	}
	var first uint64
	fmt.Sscan(figure(st, "first"), &first)
	if first < 3 {
		return fail("subscribe", "the snapshot did not compact the log: first is %d", first)
	}
	if _, err := r.s.Subscribe(ctx, rev.Index{Gen: from.Gen, I: first - 2}, store.Filter{}); !errors.Is(err, store.ErrCompacted) {
		return fail("subscribe", "Subscribe from %d, below the first index %d, returned %v, want ErrCompacted", first-2, first, err)
	}
	if _, err := r.s.Subscribe(ctx, rev.Index{Gen: from.Gen, I: first - 1}, store.Filter{}); err != nil {
		return fail("subscribe", "Subscribe from %d, at the first index %d, returned %v", first-1, first, err)
	}
	return nil
}

// 5. AsOf at each recorded index gives that index's digest; History lists each revision
// once, in order.
func (r *run) history() error {
	idx := make([]uint64, 0, len(r.after))
	for i := range r.after {
		idx = append(idx, i)
	}
	slices.Sort(idx)
	for _, i := range idx {
		got, err := r.digest(&rev.Index{Gen: rev.First, I: i})
		if err != nil {
			return err
		}
		if got != r.after[i] {
			return fail("history", "AsOf %d gives digest %s; after commit %d it was %s", i, got, i, r.after[i])
		}
	}
	v, err := r.s.Read(r.ctx, store.DefaultBudget)
	if err != nil {
		return err
	}
	defer v.Close()
	for _, id := range r.ids {
		h, err := v.History(id)
		if err != nil {
			return err
		}
		for k := 1; k < len(h); k++ {
			if h[k].Rev.N != h[k-1].Rev.N+1 || h[k].Index.I <= h[k-1].Index.I {
				return fail("history", "object %s: revision %d at %d follows %d at %d", id, h[k].Rev.N, h[k].Index.I, h[k-1].Rev.N, h[k-1].Index.I)
			}
		}
		if len(h) == 0 || h[len(h)-1].Rev.N != r.revs[id] || uint64(len(h)) != r.revs[id] {
			return fail("history", "object %s: %d revisions in its history, want %d", id, len(h), r.revs[id])
		}
	}
	return nil
}

// 6. The times never decreased over the run; the chain checks ran in replay and subscribe.
func (r *run) timesAndChain() error {
	for k := 1; k < len(r.times); k++ {
		if r.times[k][0] < r.times[k-1][0] || r.times[k][1] < r.times[k-1][1] {
			return fail("times", "commit %d: time %d and running %d go back from %d and %d",
				k, r.times[k][0], r.times[k][1], r.times[k-1][0], r.times[k-1][1])
		}
	}
	if len(r.times) < 10 {
		return fail("times", "only %d commits were timed", len(r.times))
	}
	return nil
}

// 7. pools: with the API's four readers held, each by its own goroutine, a read of the
// server's own opens at once, and a fifth API read fails after the connection wait, naming
// the API's readers. Once they are given back, an API read opens at once.
func (r *run) pools() error {
	apiStore := store.ForAPI(r.s)
	const n = store.DefaultAPIReaders
	release := make(chan struct{})
	opened := make(chan error, n)
	done := make(chan struct{}, n)
	for range n {
		go func() {
			defer func() { done <- struct{}{} }()
			v, err := apiStore.Read(r.ctx, store.Budget{Rows: 100, Time: 30 * time.Second})
			opened <- err
			if err != nil {
				return
			}
			<-release
			v.Close()
		}()
	}
	freeAll := func() {
		close(release)
		for range n {
			<-done
		}
	}
	for range n {
		if err := <-opened; err != nil {
			freeAll()
			return fail("pools", "API read with fewer than %d held: %v", n, err)
		}
	}
	t0 := time.Now()
	v, err := r.s.Read(r.ctx, store.DefaultBudget)
	took := time.Since(t0)
	if err != nil {
		freeAll()
		return fail("pools", "a server read with every API reader held: %v", err)
	}
	v.Close()
	if took > 100*time.Millisecond {
		freeAll()
		return fail("pools", "a server read with every API reader held opened in %v, over 100 ms", took)
	}
	t0 = time.Now()
	v, err = apiStore.Read(r.ctx, store.DefaultBudget)
	waited := time.Since(t0)
	if err == nil {
		v.Close()
		freeAll()
		return fail("pools", "a fifth API read opened with %d held", n)
	}
	freeAll()
	if !errors.Is(err, store.ErrReadersBusy) || !strings.Contains(err.Error(), "API readers are in use") {
		return fail("pools", "a fifth API read failed with %q, not the API readers' wait", err)
	}
	if waited < time.Second || waited > 2*time.Second {
		return fail("pools", "a fifth API read failed after %v, not within 1.0 to 2.0 s", waited)
	}
	busy := err
	t1 := time.Now()
	v, err = apiStore.Read(r.ctx, store.DefaultBudget)
	if err != nil {
		return fail("pools", "an API read after the four were given back: %v", err)
	}
	v.Close()
	fmt.Fprintf(r.out, "pools: server read in %v with %d API readers held; a fifth API read failed in %.2f s: %v; one after them opened in %v\n",
		took.Round(time.Microsecond), n, waited.Seconds(), busy, time.Since(t1).Round(time.Microsecond))
	return nil
}

// 8. nested: a goroutine that holds a view and opens a second read, through either handle,
// is refused at once with an error that names both call sites. Once the view closes, a read
// opens again.
func (r *run) nested() error {
	v, err := r.s.Read(r.ctx, store.DefaultBudget)
	if err != nil {
		return err
	}
	for _, h := range []struct {
		name string
		s    store.Store
	}{{"server", r.s}, {"API", store.ForAPI(r.s)}} {
		t0 := time.Now()
		inner, err := h.s.Read(r.ctx, store.DefaultBudget)
		took := time.Since(t0)
		if err == nil {
			inner.Close()
			v.Close()
			return fail("nested", "a second %s read on a goroutine that holds a view opened", h.name)
		}
		if !errors.Is(err, store.ErrNestedRead) || strings.Count(err.Error(), "conformance/conformance.go:") != 2 {
			v.Close()
			return fail("nested", "a second %s read failed with %q, not a nested read naming both places", h.name, err)
		}
		if took > 50*time.Millisecond {
			v.Close()
			return fail("nested", "a second %s read failed after %v, over 50 ms", h.name, took)
		}
		if h.name == "server" {
			fmt.Fprintf(r.out, "nested: refused in %v: %v\n", took.Round(time.Microsecond), err)
		}
	}
	v.Close()
	v, err = r.s.Read(r.ctx, store.DefaultBudget)
	if err != nil {
		return fail("nested", "a read after the view closed: %v", err)
	}
	return v.Close()
}

// refsTo is a reference set from src's field to the targets, each by name, resolved.
func (r *run) refsTo(kind, src ident.ID, targets ...ident.ID) entry.RefSet {
	rs := entry.RefSet{From: src, Field: field}
	for i, t := range targets {
		rs.Refs = append(rs.Refs, entry.Ref{Pos: i, Kind: kind, Tenant: r.root, Name: r.names[t], Target: t, Obl: entry.Dependency})
	}
	return rs
}

// refEntry is an update of src with the reference sets given.
func (r *run) refEntry(n int64, src ident.ID, sets ...entry.RefSet) *entry.Entry {
	e := r.update(src, r.revs[src], n)
	e.Refs = sets
	return e
}

// refChild opens the store and commits one entry with reference sets. The parent armed
// apply-rows, so the process dies after the entry's rows and before its references.
func refChild(r *run) (string, error) {
	f, err := os.ReadFile(r.dir + ".refs")
	if err != nil {
		return "", err
	}
	hdr := strings.Fields(string(f))
	if len(hdr) != 4 {
		return "", fmt.Errorf("%s.refs: want kind revision, root, writer and kind", r.dir)
	}
	var kind ident.ID
	for k, dst := range []*ident.ID{&r.kr, &r.root, &r.writer, &kind} {
		if *dst, err = ident.Parse(hdr[k]); err != nil {
			return "", err
		}
	}
	if err := r.readIDs(r.dir + ".ids"); err != nil {
		return "", err
	}
	if err := r.open(); err != nil {
		return "", err
	}
	a, b, c := r.ids[0], r.ids[1], r.ids[3]
	_, err = r.commit(r.refEntry(500, a, r.refsTo(kind, a, c), r.refsTo(kind, b, a)), "")
	if err != nil {
		return "", err
	}
	return "", errors.New("the crash point apply-rows did not fire")
}

// 9. refhistory: the reference history agrees with the references, through a crash inside
// an entry with reference sets.
func (r *run) refhistory() error {
	v, err := r.s.Read(r.ctx, store.DefaultBudget)
	if err != nil {
		return err
	}
	kr, err := v.KindRev(r.kr)
	v.Close()
	if err != nil {
		return err
	}
	kind := kr.Kind
	a, b, c, d := r.ids[0], r.ids[1], r.ids[2], r.ids[3]
	// a refers to b and to a name not yet written; c to d. Then the waiting one resolves to
	// d, and then a's references are replaced by one to c alone.
	waiting := entry.RefSet{From: a, Field: field, Refs: []entry.Ref{
		{Pos: 0, Kind: kind, Tenant: r.root, Name: r.names[b], Target: b, Obl: entry.Dependency},
		{Pos: 1, Kind: kind, Tenant: r.root, Name: "later", Obl: entry.Dependency}}}
	if _, err := r.commit(r.refEntry(400, a, waiting, r.refsTo(kind, c, d)), ""); err != nil {
		return err
	}
	e := r.update(d, r.revs[d], 401)
	e.Resolves = []entry.Resolve{{From: a, Field: field, Pos: 1, Target: d}}
	resolved, err := r.commit(e, "")
	if err != nil {
		return err
	}
	if _, err := r.commit(r.refEntry(402, a, r.refsTo(kind, a, c)), ""); err != nil {
		return err
	}
	// The child dies inside the next entry's apply; Open applies it again from the log.
	if err := r.close(); err != nil {
		return err
	}
	var w strings.Builder
	fmt.Fprintln(&w, r.kr, r.root, r.writer)
	for _, id := range r.ids {
		fmt.Fprintln(&w, id, r.revs[id], r.names[id])
	}
	if err := os.WriteFile(r.dir+".ids", []byte(w.String()), 0o600); err != nil {
		return err
	}
	if err := os.WriteFile(r.dir+".refs", []byte(fmt.Sprintln(r.kr, r.root, r.writer, kind)), 0o600); err != nil {
		return err
	}
	defer os.Remove(r.dir + ".refs")
	cmd := exec.CommandContext(r.ctx, r.child[0], append(slices.Clone(r.child[1:]), r.dir)...)
	cmd.Env = append(os.Environ(), "NEXTGEN_CRASH=apply-rows@1")
	out, cerr := cmd.CombinedOutput()
	if cerr == nil {
		return fail("refhistory", "the child was not killed at apply-rows: %s", strings.TrimSpace(string(out)))
	}
	if err := r.open(); err != nil {
		return err
	}
	v, err = r.s.Read(r.ctx, store.DefaultBudget)
	if err != nil {
		return err
	}
	defer v.Close()
	show := func(rs []store.Referrer) string {
		var out []string
		for _, x := range rs {
			out = append(out, fmt.Sprintf("%d[%d]->%s %s %s %s %d", x.Field, x.Pos, x.TargetName, x.Target, x.TargetKind, x.TargetTenant, x.Obligation))
		}
		return strings.Join(out, "; ")
	}
	now := v.Index()
	for _, id := range r.ids {
		cur, err := v.RefsFrom(id)
		if err != nil {
			return err
		}
		hist, err := v.RefsFromAt(now, id)
		if err != nil {
			return err
		}
		if show(cur) != show(hist) {
			return fail("refhistory", "object %s: references [%s], newest reference history [%s]", id, show(cur), show(hist))
		}
	}
	// The child's entry was applied by Open: b refers to a.
	got, err := v.RefsFrom(b)
	if err != nil {
		return err
	}
	if len(got) != 1 || got[0].Target != a {
		return fail("refhistory", "after the crash and Open, object %s refers to [%s], want %s", b, show(got), a)
	}
	// At the resolve's index, a referred to b and to d.
	then, err := v.RefsFromAt(resolved.Index, a)
	if err != nil {
		return err
	}
	if len(then) != 2 || then[0].Target != b || then[1].Target != d {
		return fail("refhistory", "at index %s object %s referred to [%s], want %s and %s", resolved.Index, a, show(then), b, d)
	}
	return nil
}

// 10. records: references inside a list of records (plans/typed-references.md, decision
// 14). A kind compiled by the kinds package has a list of records with two reference
// sub-fields, so their identities come from the kind's one space, as admission's do. One
// object's records are written, reordered, changed and emptied; each write's sets are made as
// admission makes them, one per reference sub-field. After each write the newest reference
// history equals the references, and at the end each earlier index still shows its write's.
func (r *run) records() error {
	kr, rej := kinds.CheckKind(json.RawMessage(`{"class": "declared", "fields": [
		{"name": "label", "type": {"base": "string"}, "default": "", "effect": "live"},
		{"name": "sources", "type": {"base": "list", "elem": {"base": "record", "fields": [
			{"name": "volume", "type": {"base": "ref", "ref": "conformance"}, "required": true},
			{"name": "path", "type": {"base": "string"}},
			{"name": "spare", "type": {"base": "ref", "ref": "conformance"}}]}}, "default": [], "effect": "live"}]}`), nil)
	if len(rej) > 0 {
		return fail("records", "the kind does not compile: %v", rej)
	}
	seen := map[kinds.FieldID]bool{}
	for _, f := range kr.Fields {
		ids := []kinds.FieldID{f.ID}
		if kinds.IsRecordList(f.Type) {
			for _, s := range f.Type.Elem.Fields {
				ids = append(ids, s.ID)
			}
		}
		for _, id := range ids {
			if seen[id] {
				return fail("records", "identity %d is held by two fields or sub-fields of one kind", id)
			}
			seen[id] = true
		}
	}
	sources, _ := kr.FieldByName("sources")
	if got := kinds.RefFieldIDs(sources); len(got) != 2 {
		return fail("records", "sources owns the reference sets %v, want two sub-fields'", got)
	}
	v, err := r.s.Read(r.ctx, store.DefaultBudget)
	if err != nil {
		return err
	}
	ckr, err := v.KindRev(r.kr)
	v.Close()
	if err != nil {
		return err
	}
	kr.ID, kr.Kind, kr.Name, kr.Tenant, kr.N = ident.New(), ident.New(), "holder", r.root, 1
	e := r.changeset()
	e.KindRevs = []kinds.KindRev{kr}
	if _, err := r.commit(e, ""); err != nil {
		return err
	}
	byName := map[string]ident.ID{}
	for id, n := range r.names {
		byName[n] = id
	}
	// sets is what admission writes for vals: one set per reference sub-field, every target
	// resolved (each obj-N exists); want is those sets as show prints them.
	sets := func(h ident.ID, vals map[kinds.FieldID]kinds.Value) ([]entry.RefSet, string) {
		var out []entry.RefSet
		var want []string
		uses := kinds.Refs(kr, vals)
		for _, f := range kr.Fields {
			for _, id := range kinds.RefFieldIDs(f) {
				rs := entry.RefSet{From: h, Field: id, Refs: []entry.Ref{}}
				for _, u := range uses {
					if u.Field != id {
						continue
					}
					t := byName[u.Name]
					rs.Refs = append(rs.Refs, entry.Ref{Pos: u.Pos, Kind: ckr.Kind, Tenant: r.root, Name: u.Name, Target: t, Obl: entry.Dependency})
					want = append(want, fmt.Sprintf("%d[%d]->%s %s", id, u.Pos, u.Name, t))
				}
				out = append(out, rs)
			}
		}
		return out, strings.Join(want, "; ")
	}
	show := func(rs []store.Referrer) string {
		var out []string
		for _, x := range rs {
			out = append(out, fmt.Sprintf("%d[%d]->%s %s", x.Field, x.Pos, x.TargetName, x.Target))
		}
		return strings.Join(out, "; ")
	}
	h := ident.New()
	writes := []string{
		`[{"volume": "obj-0", "path": "/a", "spare": "obj-1"}, {"volume": "obj-2", "path": "/b"}]`,
		`[{"volume": "obj-2", "path": "/b"}, {"volume": "obj-0", "path": "/a", "spare": "obj-1"}]`, // reordered
		`[{"volume": "obj-3", "path": "/c"}, {"path": "/d", "volume": "obj-3", "spare": "obj-2"}]`, // changed
		`[]`, // emptied
	}
	type point struct {
		at   rev.Index
		want string
	}
	var points []point
	for i, w := range writes {
		vals, rej := kinds.Validate(kr, map[string]json.RawMessage{"sources": json.RawMessage(w)})
		if len(rej) > 0 {
			return fail("records", "write %d does not validate: %v", i, rej)
		}
		if n, want := len(kinds.Refs(kr, vals)), []int{3, 3, 3, 0}[i]; n != want {
			return fail("records", "write %d holds %d references, want %d", i, n, want)
		}
		row := entry.Row{Op: entry.Update, KindRev: kr.ID, ID: h, Tenant: r.root, Name: "holder-0",
			Rev: rev.Revision{Gen: rev.First, N: r.revs[h] + 1}, Prev: rev.Revision{Gen: rev.First, N: r.revs[h]}, Writer: r.writer,
			Set: map[kinds.FieldID]kinds.Value{sources.ID: vals[sources.ID]}}
		if i == 0 {
			row.Op, row.Prev, row.Set = entry.Insert, rev.Revision{}, vals
		}
		e := r.changeset()
		e.Rows = []entry.Row{row}
		var want string
		e.Refs, want = sets(h, vals)
		c, err := r.commit(e, "")
		if err != nil {
			return err
		}
		v, err := r.s.Read(r.ctx, store.DefaultBudget)
		if err != nil {
			return err
		}
		cur, err := v.RefsFrom(h)
		var hist []store.Referrer
		if err == nil {
			hist, err = v.RefsFromAt(v.Index(), h)
		}
		v.Close()
		if err != nil {
			return err
		}
		if show(cur) != want {
			return fail("records", "after write %d the references are [%s], want [%s]", i, show(cur), want)
		}
		if show(hist) != want {
			return fail("records", "after write %d the newest reference history is [%s], want [%s]", i, show(hist), want)
		}
		points = append(points, point{c.Index, want})
	}
	v, err = r.s.Read(r.ctx, store.DefaultBudget)
	if err != nil {
		return err
	}
	defer v.Close()
	for i, p := range points {
		got, err := v.RefsFromAt(p.at, h)
		if err != nil {
			return err
		}
		if show(got) != p.want {
			return fail("records", "at index %s (write %d) the references were [%s], want [%s]", p.at, i, show(got), p.want)
		}
	}
	return nil
}

// retire is an entry that begins id's retirement, and tombstone one that ends it.
func (r *run) retire(id ident.ID) *entry.Entry {
	e := r.changeset()
	e.Rows = []entry.Row{{Op: entry.Retire, KindRev: r.kr, ID: id, Tenant: r.root, Name: r.names[id],
		Rev: rev.Revision{Gen: rev.First, N: r.revs[id] + 1}, Prev: rev.Revision{Gen: rev.First, N: r.revs[id]}, Writer: r.writer}}
	return e
}

func (r *run) tombstone(id ident.ID) *entry.Entry {
	e := r.retire(id)
	e.Rows[0].Op = entry.Tombstone
	return e
}

// 11. retirement: a retiring object keeps its references until its tombstone, and an object
// a dependency reference resolves to is not tombstoned.
func (r *run) retirement() error {
	v, err := r.s.Read(r.ctx, store.DefaultBudget)
	if err != nil {
		return err
	}
	kr, err := v.KindRev(r.kr)
	v.Close()
	if err != nil {
		return err
	}
	kind := kr.Kind
	// from refers to to; both are new, so no earlier check's references touch them.
	from, to, both := ident.New(), ident.New(), ident.New()
	for i, id := range []ident.ID{from, to, both} {
		if _, err := r.commit(r.insert(id, fmt.Sprintf("retire-%d", i), int64(i)), ""); err != nil {
			return err
		}
	}
	if _, err := r.commit(r.refEntry(600, from, r.refsTo(kind, from, to)), ""); err != nil {
		return err
	}
	if _, err := r.commit(r.refEntry(601, both, r.refsTo(kind, both, to)), ""); err != nil {
		return err
	}
	state := func(id ident.ID, want store.State) error {
		v, err := r.s.Read(r.ctx, store.DefaultBudget)
		if err != nil {
			return err
		}
		defer v.Close()
		o, err := v.ObjectByID(id)
		if err != nil {
			return err
		}
		if o.State != want {
			return fail("retirement", "object %s is %s, want %s", r.names[id], o.State, want)
		}
		return nil
	}
	// refs reads what src refers to now, what it referred to at an index, and who refers to to.
	refs := func(src ident.ID, at *rev.Index) (held, referrers []ident.ID, err error) {
		v, err := r.s.Read(r.ctx, store.DefaultBudget)
		if err != nil {
			return nil, nil, err
		}
		defer v.Close()
		var rs []store.Referrer
		if at == nil {
			rs, err = v.RefsFrom(src)
		} else {
			rs, err = v.RefsFromAt(*at, src)
		}
		if err != nil {
			return nil, nil, err
		}
		for _, x := range rs {
			held = append(held, x.Target)
		}
		back, err := v.Referrers(to)
		if err != nil {
			return nil, nil, err
		}
		for _, x := range back {
			referrers = append(referrers, x.From.ID)
		}
		return held, referrers, nil
	}

	// A retire entry writes no reference set: the object's references are as they were, and
	// its target still counts it.
	if _, err := r.commit(r.retire(from), ""); err != nil {
		return err
	}
	if err := state(from, store.Retiring); err != nil {
		return err
	}
	held, back, err := refs(from, nil)
	if err != nil {
		return err
	}
	if len(held) != 1 || held[0] != to || !slices.Contains(back, from) {
		return fail("retirement", "after its retire entry, %s refers to %v and %s is referred to by %v; want the reference kept",
			r.names[from], held, r.names[to], back)
	}
	// A tombstone of an object a dependency reference resolves to fails with its own verdict
	// and changes nothing.
	if _, err := r.commit(r.retire(to), ""); err != nil {
		return err
	}
	before, err := r.digest(nil)
	if err != nil {
		return err
	}
	st0 := r.s.Status()
	if _, err := r.commit(r.tombstone(to), store.VerdictHeld); err != nil {
		return err
	}
	after, err := r.digest(nil)
	if err != nil {
		return err
	}
	if after != before {
		return fail("retirement", "a failed tombstone moved the digest from %s to %s", before, after)
	}
	if got, want := r.s.Status().FailedBy[store.VerdictHeld], st0.FailedBy[store.VerdictHeld]+1; got != want {
		return fail("retirement", "failed_%s is %d, want %d", store.VerdictHeld, got, want)
	}
	if err := state(to, store.Retiring); err != nil {
		return err
	}
	if held, back, err = refs(from, nil); err != nil {
		return err
	} else if len(held) != 1 || !slices.Contains(back, from) {
		return fail("retirement", "a failed tombstone changed the references: %s refers to %v, %s is referred to by %v",
			r.names[from], held, r.names[to], back)
	}
	// The tombstone empties the object's references. The newest reference history says so,
	// and the index before still shows them.
	prior := r.s.Status().Applied
	if _, err := r.commit(r.tombstone(from), ""); err != nil {
		return err
	}
	if err := state(from, store.Retired); err != nil {
		return err
	}
	now := r.s.Status().Applied
	if held, back, err = refs(from, nil); err != nil {
		return err
	} else if len(held) != 0 || slices.Contains(back, from) {
		return fail("retirement", "after its tombstone, %s refers to %v and %s is referred to by %v", r.names[from], held, r.names[to], back)
	}
	if held, _, err = refs(from, &now); err != nil {
		return err
	} else if len(held) != 0 {
		return fail("retirement", "the newest reference history of %s holds %v after its tombstone", r.names[from], held)
	}
	if held, _, err = refs(from, &prior); err != nil {
		return err
	} else if len(held) != 1 || held[0] != to {
		return fail("retirement", "at index %s, before its tombstone, %s referred to %v, want %s", prior, r.names[from], held, to)
	}
	// One entry that retires and tombstones an object: both rows apply, its references go,
	// and then nothing refers to the target, whose own tombstone applies.
	e := r.retire(both)
	t := r.tombstone(both).Rows[0]
	t.Rev.N, t.Prev.N = e.Rows[0].Rev.N+1, e.Rows[0].Rev.N
	e.Rows = append(e.Rows, t)
	if _, err := r.commit(e, ""); err != nil {
		return err
	}
	if err := state(both, store.Retired); err != nil {
		return err
	}
	if held, back, err = refs(both, nil); err != nil {
		return err
	} else if len(held) != 0 || len(back) != 0 {
		return fail("retirement", "after one entry retired and tombstoned it, %s refers to %v and %s is referred to by %v",
			r.names[both], held, r.names[to], back)
	}
	if _, err := r.commit(r.tombstone(to), ""); err != nil {
		return err
	}
	if err := state(to, store.Retired); err != nil {
		return err
	}
	before, err = r.digest(nil)
	if err != nil {
		return err
	}
	if err := r.close(); err != nil {
		return err
	}
	if err := r.open(); err != nil {
		return err
	}
	if after, err = r.digest(nil); err != nil {
		return err
	}
	if after != before {
		return fail("retirement", "the digest was %s before Close, %s after Open", before, after)
	}
	if held, back, err = refs(both, nil); err != nil {
		return err
	} else if len(held) != 0 || len(back) != 0 {
		return fail("retirement", "after Open, %s refers to %v and %s is referred to by %v", r.names[both], held, r.names[to], back)
	}
	return nil
}
