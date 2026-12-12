package admission

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/release"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// A newer release on an older store (plans/stage3.md, slice 1). At start, before anything is
// admitted, the release compares what it needs with what the store holds and prints a plan.
// It then brings the store forward with one finalize entry, when every change is compatible,
// or refuses the store, naming each refused change, and writes no store entry. The version rules are
// decision 6's:
//   - a store at a cluster version above this release is refused;
//   - a store at this release's version whose seed kinds differ from this build's was made by
//     another build of the release, and is refused;
//   - a store at a lower version is brought forward when every change is compatible;
//   - the same finalize entry writes this release's controller declarations: each seeded
//     controller's whose stored declaration differs or is missing, and retires each one the
//     release no longer seeds, unless a case declarations.go names refuses the store
//     (plans/carry-forward.md, "Build log: controller declarations").
//
// ADR 0020's rule that a member refuses a store more than one release below it is not
// enforced (decision 6 (b)): compatible changes compose.

// ReleasePlan is what this release would do to a store.
type ReleasePlan struct {
	From, To int // the store's cluster version, and this release's
	Kinds    kinds.ReleasePlan
	Actors   []string // the controllers the store has no actor for
	// Decls is what the finalize entry does to each controller's declaration that is not
	// this release's (kinds.PlanDeclarations).
	Decls []kinds.DeclStep
	// Declarations says, for each controller whose declaration the release does not bring
	// forward, why: any line here refuses the store (declarations.go).
	Declarations []string
	// Refusal is why the store is refused, or nil. A refused store is not written.
	Refusal error

	gen      rev.Gen
	root     ident.ID
	writer   ident.ID                // the release's actor
	kindKR   kinds.KindRev           // the kind that describes kinds, as stored
	actorKR  kinds.KindRev           // the actor kind, as stored
	ctlKR    kinds.KindRev           // the controller kind, as stored, or zero when it is not
	kindObjs map[string]store.Object // the root tenant's kind objects, by name
	declObjs map[string]store.Object // the root tenant's live declarations, by name
	final    *entry.Entry            // the finalize entry, built and checked by ReadPlan
	// unapplied is why the finalize entry would fail the applier's checks, or "".
	unapplied string
}

// Changes says whether the store needs a finalize entry.
func (p *ReleasePlan) Changes() bool { return p.Refusal == nil && p.From < p.To }

// Lines is the plan as printed: each kind's line, indented two spaces, then its changes,
// indented four; each controller's new actor; each controller's declaration written or
// retired; and the cluster version. A refused change starts with its code, as error[CODE].
func (p *ReleasePlan) Lines() []string {
	var out []string
	for _, st := range p.Kinds.Steps {
		for _, l := range st.Lines {
			text := strings.TrimLeft(l.Text, " ")
			indent := l.Text[:len(l.Text)-len(text)]
			if indent == "" {
				indent = "  "
			}
			if l.Code != "" {
				text = "error[" + l.Code + "] " + text
			}
			out = append(out, indent+text)
		}
	}
	for _, c := range p.Actors {
		out = append(out, "  + actor controller:"+c)
	}
	for _, st := range p.Decls {
		out = append(out, st.Lines()...)
	}
	for _, d := range p.Declarations {
		out = append(out, fmt.Sprintf("  error[%s] %s", CodeDeclarations, d))
	}
	if p.unapplied != "" {
		out = append(out, fmt.Sprintf("  error[%s] the finalize entry would not apply: %s", kinds.CodeNotApplied, p.unapplied))
	}
	if p.From != p.To {
		out = append(out, fmt.Sprintf("  cluster version %d -> %d", p.From, p.To))
	}
	return out
}

// SchemaObjects is how many schema objects the finalize entry adds to the database file.
func (p *ReleasePlan) SchemaObjects() int {
	n := 0
	for _, st := range p.Kinds.Steps {
		n += store.SchemaObjectsDelta(st.From, st.To)
	}
	return n
}

// WaitApplied waits, up to d, until the member has applied every entry in its log.
func WaitApplied(ctx context.Context, s store.Store, d time.Duration) error {
	for deadline := time.Now().Add(d); ; {
		st := s.Status()
		if st.Applied.I >= st.Last {
			return nil
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("admission: the member applied %d of %d entries within %v", st.Applied.I, st.Last, d)
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(10 * time.Millisecond):
		}
	}
}

// ReadPlan reads the store and plans what this release would do to it. It writes nothing:
// restore runs it as a dry run on its copy. The caller waits for the member to apply its log.
func ReadPlan(ctx context.Context, s store.Store, b store.Budget) (*ReleasePlan, error) {
	bootstrap := s.Status().BootstrapIndex // before the view: Status reads the store itself
	v, err := s.Read(ctx, b)
	if err != nil {
		return nil, err
	}
	defer v.Close()
	p := &ReleasePlan{To: release.Version, gen: v.Index().Gen, kindObjs: map[string]store.Object{}, declObjs: map[string]store.Object{}}
	if p.From, err = v.ClusterVersion(); err != nil {
		return nil, err
	}
	if p.From > p.To {
		p.Refusal = fmt.Errorf("this store is at cluster version %d, above release %d: a release does not open a store that a newer release brought forward (%s); start it with release %d or later",
			p.From, p.To, kinds.CodeStoreNewer, p.From)
		return p, nil
	}
	root, err := v.Tenant(kinds.RootTenant)
	if err != nil {
		return nil, err
	}
	p.root = root.ID
	if p.kindKR, err = v.Kind(root.ID, "kind"); err != nil {
		return nil, err
	}
	if p.actorKR, err = v.Kind(root.ID, "actor"); err != nil {
		return nil, err
	}
	// A store made before the controller kind has none: the entry adds it as a new seed kind.
	if p.ctlKR, err = v.Kind(root.ID, "controller"); err != nil && !errors.Is(err, store.ErrNotFound) {
		return nil, err
	}
	actors, err := v.Actors()
	if err != nil {
		return nil, err
	}
	have := map[string]bool{}
	ctlActors := map[string]ident.ID{}
	for _, x := range actors {
		switch {
		case x.Type == kinds.ActorRelease && x.Display == kinds.ReleaseActor && x.State == store.Live:
			p.writer = x.ID
		case x.Type == kinds.ActorController && x.State == store.Live:
			have[x.Display] = true
			ctlActors[x.Display] = x.ID
		}
	}
	if p.writer.IsZero() {
		return nil, errors.New("the store has no release actor")
	}
	for _, c := range kinds.Controllers {
		if !have[c] {
			p.Actors = append(p.Actors, c)
		}
	}
	// The root tenant's kinds, each at its current revision, and who last wrote its kind object.
	stored := map[string]kinds.StoredKind{}
	for after := (store.Position{}); ; {
		objs, nextPos, err := v.List(root.ID, p.kindKR.Kind, after, 1000)
		if err != nil {
			return nil, err
		}
		for _, o := range objs {
			if o.State != store.Live {
				continue
			}
			kr, err := v.Kind(root.ID, o.Name)
			if err != nil {
				return nil, err
			}
			sk := kinds.StoredKind{Rev: kr, ByRelease: o.Writer == p.writer}
			if !sk.ByRelease {
				// A person may change a kind the release declared, in the fields the
				// release's code does not read (slice 3). The kind is still the release's;
				// the fields it never wrote are the person's, and are kept.
				if sk.ByRelease, sk.ReleaseFields, err = releaseWrote(v, o.ID, p.writer); err != nil {
					return nil, err
				}
			}
			stored[o.Name] = sk
			p.kindObjs[o.Name] = o
		}
		if nextPos.Done() {
			break
		}
		after = nextPos
	}
	// A new seed kind's name held by a tenant below the root.
	taken := map[string][]string{}
	for _, name := range kinds.SeedNames() {
		if _, ok := stored[name]; ok {
			continue
		}
		ts, err := v.KindTenants(name)
		if err != nil {
			return nil, err
		}
		for _, id := range ts {
			t, err := v.TenantByID(id)
			if err != nil {
				return nil, err
			}
			taken[name] = append(taken[name], t.Path)
		}
	}
	p.Kinds = kinds.PlanRelease(stored, taken)
	differs := len(p.Kinds.Steps) > 0 || len(p.Actors) > 0
	var codes []string
	for _, l := range p.Kinds.Refused() {
		codes = append(codes, l.Code)
	}
	switch {
	case p.From == p.To && differs && len(codes) > 0:
		p.Refusal = fmt.Errorf("this store was made by another build of release %d: its seed differs from this build's (%s), and no release brings it forward: %d changes are refused (%s); start it with the build that made it, or start this build on a new directory",
			p.To, kinds.CodeSameRelease, len(codes), strings.Join(dedupe(codes), ", "))
	case p.From == p.To && differs:
		p.Refusal = fmt.Errorf("this store was made by another build of release %d: its seed differs from this build's (%s); raise the release to bring it forward",
			p.To, kinds.CodeSameRelease)
	case len(codes) > 0:
		p.Refusal = fmt.Errorf("release %d does not bring this store forward from cluster version %d: %d changes are refused (%s), and nothing is written; start it with the release that made it, or start this release on a new directory",
			p.To, p.From, len(codes), strings.Join(dedupe(codes), ", "))
	}
	if p.Refusal == nil {
		if p.Refusal, err = usageRefusal(v, root.ID, bootstrap); err != nil { // usage.go
			return nil, err
		}
	}
	if p.Refusal == nil {
		// The root tenant's kinds as they are after the entry: what this release's
		// declarations are checked against.
		after := map[string]kinds.KindRev{}
		for name, sk := range stored {
			after[name] = sk.Rev
		}
		for _, st := range p.Kinds.Steps {
			after[st.Name] = st.To
		}
		if err = p.planDeclarations(v, ctlActors, after); err != nil { // declarations.go
			return nil, err
		}
	}
	if !p.Changes() {
		return p, nil
	}
	// The finalize entry is built here and run through the applier's own checks, so a plan
	// that is accepted is one that applies: the server's start and restore's dry run both
	// refuse an entry that would be committed and then fail. Nothing here reads the store.
	e, err := p.entry()
	if err == nil {
		known := []kinds.KindRev{p.kindKR, p.actorKR}
		if !p.ctlKR.ID.IsZero() {
			known = append(known, p.ctlKR)
		}
		for _, st := range p.Kinds.Steps {
			if st.From != nil {
				known = append(known, *st.From)
			}
		}
		err = store.CheckEntry(e, known)
	}
	if err != nil {
		p.unapplied = err.Error()
		p.Refusal = fmt.Errorf("release %d does not bring this store forward from cluster version %d: its finalize entry would not apply (%s), and nothing is written; this is a defect of the release: start the store with the release that made it",
			p.To, p.From, kinds.CodeNotApplied)
		return p, nil
	}
	p.final = e
	return p, nil
}

// releaseWrote reads a kind object's history for the newest revision the release's actor
// wrote: whether there is one, and the identities of the fields it held then.
func releaseWrote(v store.View, id, writer ident.ID) (bool, []kinds.FieldID, error) {
	hist, err := v.History(id)
	if err != nil {
		return false, nil, err
	}
	for i := len(hist) - 1; i >= 0; i-- {
		h := hist[i]
		if h.Writer != writer {
			continue
		}
		var fs []kinds.Field
		if j := h.Fields[kinds.KindFieldFields].JSON; j != nil {
			if err := json.Unmarshal(j, &fs); err != nil {
				return false, nil, fmt.Errorf("kind %s: its fields as the release wrote them: %w", h.Name, err)
			}
		}
		ids := make([]kinds.FieldID, 0, len(fs))
		for _, f := range fs {
			ids = append(ids, f.ID)
		}
		return true, ids, nil
	}
	return false, nil, nil
}

func dedupe(xs []string) []string {
	var out []string
	seen := map[string]bool{}
	for _, x := range xs {
		if !seen[x] {
			seen[x] = true
			out = append(out, x)
		}
	}
	return out
}

// Finalized says what Finalize did.
type Finalized struct {
	Index   rev.Index // the finalize entry's log index, when one was written
	Written bool
}

// Finalize runs after Run and before anything is admitted. It plans what this release needs
// of the store, prints the plan to out, and then refuses the store, writing no store entry, or
// brings it forward with one finalize entry. A store this release needs nothing of gets no
// entry and no line, so a restart after a finalize adds nothing.
func (a *Admitter) Finalize(ctx context.Context, out io.Writer) (Finalized, error) {
	if err := WaitApplied(ctx, a.s, a.o.CommitDeadline); err != nil {
		return Finalized{}, err
	}
	p, err := ReadPlan(ctx, a.s, a.o.Budget)
	if err != nil {
		return Finalized{}, fmt.Errorf("admission: reading the store for this release's plan: %w", err)
	}
	if p.Refusal != nil {
		if lines := p.Lines(); len(lines) > 0 && p.From <= p.To {
			// No store entry is written. The log is not byte for byte as it was: the node
			// is elected before the store is read, so the term, an election entry and the
			// clean-stop marker change (slice 2's verification, finding 4).
			fmt.Fprintf(out, "release %d refuses this store at cluster version %d, and writes no store entry. The plan:\n", p.To, p.From)
			for _, l := range lines {
				fmt.Fprintln(out, l)
			}
		}
		return Finalized{}, p.Refusal
	}
	if !p.Changes() {
		return Finalized{}, nil
	}
	fmt.Fprintf(out, "release %d brings this store forward from cluster version %d, in one finalize entry that adds %d schema objects. The plan:\n",
		p.To, p.From, p.SchemaObjects())
	for _, l := range p.Lines() {
		fmt.Fprintln(out, l)
	}
	e := p.final
	cctx, cancel := context.WithTimeout(ctx, a.o.CommitDeadline)
	defer cancel()
	c, err := a.s.Commit(cctx, e)
	if err != nil {
		return Finalized{}, fmt.Errorf("admission: the finalize entry's fate is unknown: %w", err)
	}
	if c.Failed != "" {
		return Finalized{}, errors.New("admission: the finalize entry failed to apply: " + c.Failed)
	}
	fmt.Fprintf(out, "finalize written at index %s: cluster version %d\n", c.Index, p.To)
	return Finalized{Index: c.Index, Written: true}, nil
}

// entry builds the finalize entry: row-level parts only. The new kind revisions (a new kind's
// with tables of its own, a changed kind's extending its tables), the kind objects they
// describe, an actor for each new controller, this release's declaration of each controller
// whose stored one differs or is missing, the retirement of each declaration the release no
// longer seeds, and the new cluster version. Its writer is the release's actor. It is one
// entry, applied in one transaction: after it every kind and declaration of the release is
// stored, or, when it fails, nothing is.
func (p *ReleasePlan) entry() (*entry.Entry, error) {
	e := &entry.Entry{V: entry.Format, Gen: p.gen, Type: entry.FinalizeT, Release: &entry.Release{From: p.From, To: p.To}}
	revs := map[string]kinds.KindRev{}
	for _, st := range p.Kinds.Steps {
		to := st.To
		to.ID = ident.New()
		if st.New() {
			to.Kind, to.Tenant, to.N = ident.New(), p.root, 1
		}
		e.KindRevs = append(e.KindRevs, to)
		revs[st.Name] = to
	}
	kindKR := p.kindKR
	if k, ok := revs["kind"]; ok {
		kindKR = k
	}
	for _, st := range p.Kinds.Steps {
		to := revs[st.Name]
		vals := to.ObjectValues(kindKR)
		if st.New() {
			e.Rows = append(e.Rows, entry.Row{Op: entry.Insert, KindRev: kindKR.ID, ID: to.Kind, Tenant: p.root, Name: st.Name,
				Rev: rev.Revision{Gen: p.gen, N: 1}, Writer: p.writer, Set: vals})
			continue
		}
		o, ok := p.kindObjs[st.Name]
		if !ok {
			return nil, fmt.Errorf("admission: the kind %s has no kind object", st.Name)
		}
		// A field the kind that describes kinds gains in this entry reads its default in the
		// stored object (extendTable), so it is compared as that and not written again.
		stored := kinds.WithDefaults(kindKR, o.Fields)
		set, old := map[kinds.FieldID]kinds.Value{}, map[kinds.FieldID]kinds.Value{}
		for id, x := range vals {
			if prev, ok := stored[id]; !ok || !kinds.Equal(prev, x) {
				set[id], old[id] = x, prev
			}
		}
		if len(set) == 0 {
			continue
		}
		e.Rows = append(e.Rows, entry.Row{Op: entry.Update, KindRev: kindKR.ID, ID: o.ID, Tenant: o.Tenant, Name: o.Name,
			Rev: o.Rev.Next(p.gen), Prev: o.Rev, Writer: p.writer, Set: set, Old: old})
	}
	actorKR := p.actorKR
	if k, ok := revs["actor"]; ok {
		actorKR = k
	}
	for _, c := range p.Actors {
		d, _ := json.Marshal(c)
		t, _ := json.Marshal(kinds.ActorController)
		vals, rej := kinds.Validate(actorKR, map[string]json.RawMessage{"display": d, "type": t})
		if len(rej) > 0 {
			return nil, fmt.Errorf("admission: the actor of controller %s does not check: %v", c, rej)
		}
		id := ident.New()
		e.Rows = append(e.Rows, entry.Row{Op: entry.Insert, KindRev: actorKR.ID, ID: id, Tenant: p.root, Name: id.String(),
			Rev: rev.Revision{Gen: p.gen, N: 1}, Writer: p.writer, Set: vals})
	}
	rows, err := p.declarationRows(revs)
	if err != nil {
		return nil, err
	}
	e.Rows = append(e.Rows, rows...)
	return e, nil
}

// declarationRows are the finalize entry's rows for the plan's declaration steps, each in the
// controller kind as it is after the entry: an insert for a controller the store holds no
// declaration for, an update of the fields that differ for one whose declaration changes, as
// the seed writes them, and a retire and a tombstone for one the release no longer seeds. The
// retired controller's actor stays: its decisions name it.
func (p *ReleasePlan) declarationRows(revs map[string]kinds.KindRev) ([]entry.Row, error) {
	if len(p.Decls) == 0 {
		return nil, nil
	}
	ctlKR := p.ctlKR
	if k, ok := revs["controller"]; ok {
		ctlKR = k
	}
	if ctlKR.ID.IsZero() {
		return nil, errors.New("admission: the store has no controller kind, and the entry adds none")
	}
	var rows []entry.Row
	for _, st := range p.Decls {
		if st.Op == kinds.DeclRetire {
			o, ok := p.declObjs[st.Name]
			if !ok {
				return nil, fmt.Errorf("admission: controller %s has no stored declaration to retire", st.Name)
			}
			retire := entry.Row{Op: entry.Retire, KindRev: ctlKR.ID, ID: o.ID, Tenant: o.Tenant, Name: o.Name,
				Rev: o.Rev.Next(p.gen), Prev: o.Rev, Writer: p.writer}
			rows = append(rows, retire, entry.Row{Op: entry.Tombstone, KindRev: ctlKR.ID, ID: o.ID, Tenant: o.Tenant, Name: o.Name,
				Rev: retire.Rev.Next(p.gen), Prev: retire.Rev, Writer: p.writer})
			continue
		}
		vals, rej := kinds.Validate(ctlKR, st.Want.Fields())
		if len(rej) > 0 {
			return nil, fmt.Errorf("admission: this release's declaration of controller %s does not check: %v", st.Name, rej)
		}
		if st.Op == kinds.DeclAdd {
			rows = append(rows, entry.Row{Op: entry.Insert, KindRev: ctlKR.ID, ID: ident.New(), Tenant: p.root, Name: st.Name,
				Rev: rev.Revision{Gen: p.gen, N: 1}, Writer: p.writer, Set: vals})
			continue
		}
		o, ok := p.declObjs[st.Name]
		if !ok {
			return nil, fmt.Errorf("admission: controller %s has no stored declaration to change", st.Name)
		}
		stored := kinds.WithDefaults(ctlKR, o.Fields)
		set, old := map[kinds.FieldID]kinds.Value{}, map[kinds.FieldID]kinds.Value{}
		for id, x := range vals {
			if prev, ok := stored[id]; !ok || !kinds.Equal(prev, x) {
				set[id], old[id] = x, prev
			}
		}
		if len(set) == 0 {
			continue
		}
		rows = append(rows, entry.Row{Op: entry.Update, KindRev: ctlKR.ID, ID: o.ID, Tenant: o.Tenant, Name: o.Name,
			Rev: o.Rev.Next(p.gen), Prev: o.Rev, Writer: p.writer, Set: set, Old: old})
	}
	return rows, nil
}
