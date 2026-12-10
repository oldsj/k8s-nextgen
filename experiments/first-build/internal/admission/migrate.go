package admission

import (
	"fmt"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// A change to a kind a tenant declared (plans/stage3.md, slice 3). kinds.CheckKindChange
// decides what the change is; here each live and retiring object of the kind, in the tenant
// that declares it and every tenant below, is checked against the new revision, and, when the
// change rewrites values, gets a move row with all its new values. Everything goes in the
// changeset's one entry, with the new revision and the kind object's update, so a crash
// leaves the kind wholly old or wholly new. The scan is this turn's one read.

// MigrationMaxBytes caps a migration's encoded entry until the benchmark measures one:
// half the entry cap (decision 16).
const MigrationMaxBytes = entry.MaxBytes / 2

// CodeScanCount refuses a kind change whose scan checked a different number of objects than
// the store holds of the kind in the tenants scanned: a defect of the build, never of the
// change (found by slice 3's verification).
const CodeScanCount = "P0520"

// warnRewrite is not a refusal: the code of the warning a tenant's next write to an object another
// tenant's migration rewrote carries (decision 17).
const warnRewrite = "W0801"

// migration is one kind change in a changeset.
type migration struct {
	ch   *kinds.Change
	pd   *pending     // the kind object's update
	obj  store.Object // the kind object as read
	plan MigrationPlan
	rows []entry.Row // the move rows
	refs []entry.RefSet
}

// scan checks every object of m's kind against the new revision and builds its move rows and
// its part of the plan. Rejections name each object that the steps do not carry.
func (a *Admitter) scan(v store.View, t store.Tenant, m *migration, gen rev.Gen, reject func(code, object, field, format string, args ...any)) error {
	ch := m.ch
	m.plan = MigrationPlan{Kind: ch.From.Name, From: ch.From.N, To: ch.To.N, Extends: !ch.Rewrite}
	for _, l := range ch.Lines {
		text := strings.TrimLeft(l.Text, " ")
		m.plan.Lines = append(m.plan.Lines, text)
	}
	if !ch.Scan {
		return nil
	}
	tenants, err := subtree(v, t)
	if err != nil {
		return err
	}
	refused := 0
	byTenant := map[string]*TenantRewrite{}
	var order []string
	for _, u := range tenants {
		for after := (store.Position{}); ; {
			objs, nextPos, err := v.List(u.ID, ch.From.Kind, after, 1000)
			if err != nil {
				return err
			}
			for _, o := range objs {
				if o.State != store.Live && o.State != store.Retiring {
					continue
				}
				m.plan.Checked++
				nw, rej := ch.Migrate(o.Fields)
				if len(rej) > 0 {
					if refused++; refused <= 20 {
						for _, r := range rej {
							reject(r.Code, o.Name, r.Field, "%s %s in tenant %s does not fit %s revision %d, and no step carries it: %s",
								ch.From.Name, o.Name, u.Path, ch.From.Name, ch.To.N, r.Message)
						}
					}
					continue
				}
				if !ch.Rewrite {
					continue
				}
				m.rows = append(m.rows, entry.Row{Op: entry.Move, KindRev: ident.ID{}, From: o.KindRev, ID: o.ID, Tenant: o.Tenant,
					Name: o.Name, Rev: o.Rev.Next(gen), Prev: o.Rev, Writer: o.Writer, Set: nw, Retiring: o.State == store.Retiring})
				// A dropped field's references go in the same entry: its own set, or each
				// reference sub-field's for a list of records. A retiring object keeps its
				// references until its tombstone, so a dropped field's go for it too.
				for _, f := range ch.From.Fields {
					if _, kept := ch.To.Field(f.ID); kept {
						continue
					}
					for _, id := range kinds.RefFieldIDs(f) {
						m.refs = append(m.refs, entry.RefSet{From: o.ID, Field: id, Refs: []entry.Ref{}})
					}
				}
				tr := byTenant[u.Path]
				if tr == nil {
					tr = &TenantRewrite{Tenant: u.Path}
					byTenant[u.Path] = tr
					order = append(order, u.Path)
				}
				tr.Objects = append(tr.Objects, RewrittenObject{Name: o.Name, ID: o.ID, Writer: v.ActorName(o.Writer),
					Retiring: o.State == store.Retiring, Changes: ch.Diff(o.Fields, nw)})
			}
			if nextPos.Done() {
				break
			}
			after = nextPos
		}
	}
	// A second check, in the same read: the scan read every live and retiring object the
	// store holds of the kind in these tenants, in any revision's tables. A scan that missed
	// one would accept a change that object breaks, or propose an entry that fails at apply.
	held := 0
	for _, u := range tenants {
		n, err := v.Holding(u.ID, ch.From.Kind)
		if err != nil {
			return err
		}
		held += n
	}
	if held != m.plan.Checked {
		reject(CodeScanCount, ch.From.Name, "", "the scan checked %d objects of kind %s, and the store holds %d live or retiring in tenant %s and below; nothing is proposed: this is a defect of the build",
			m.plan.Checked, ch.From.Name, held, t.Path)
	}
	if refused > 20 {
		reject(kinds.CodeStep, ch.From.Name, "", "and %d more objects the steps do not carry", refused-20)
	}
	for _, p := range order {
		tr := byTenant[p]
		m.plan.Tenants = append(m.plan.Tenants, *tr)
		m.plan.Rewritten += len(tr.Objects)
		if p != t.Path {
			m.plan.Told = append(m.plan.Told, fmt.Sprintf("warning[%s]: tenant %s: %d of its %s objects are rewritten by tenant %s's change to kind %s; its next write to each says so",
				warnRewrite, p, len(tr.Objects), ch.From.Name, t.Path, ch.From.Name))
		}
	}
	return nil
}

// subtree is t and every tenant below it, t first, each tenant's children in name order.
func subtree(v store.View, t store.Tenant) ([]store.Tenant, error) {
	root, err := v.Tenant(kinds.RootTenant)
	if err != nil {
		return nil, err
	}
	tk, err := v.Kind(root.ID, "tenant")
	if err != nil {
		return nil, err
	}
	out := []store.Tenant{t}
	for i := 0; i < len(out); i++ {
		u := out[i]
		for after := (store.Position{}); ; {
			objs, nextPos, err := v.List(u.ID, tk.Kind, after, 1000)
			if err != nil {
				return nil, err
			}
			for _, o := range objs {
				if o.ID == u.ID {
					continue // the root tenant's object is in the root tenant
				}
				out = append(out, store.Tenant{ID: o.ID, Parent: u.ID, Path: u.Path + "/" + o.Name})
			}
			if nextPos.Done() {
				break
			}
			after = nextPos
		}
	}
	return out, nil
}

// rewriteWarning is the warning for a write to cur, an object of kind kr in tenant t, whose
// current revision a migration declared in another tenant wrote: the write is the object's
// first since (decision 17). The migration's entry wrote a revision of the kind object and
// the object together, so they share a changeset; the kind object's history is read once per
// kind and turn.
func rewriteWarning(v store.View, t store.Tenant, kr kinds.KindRev, cur store.Object, cache map[ident.ID][]store.Object) (string, error) {
	if kr.Tenant == t.ID || cur.Changeset.IsZero() {
		return "", nil
	}
	hist, ok := cache[kr.Kind]
	if !ok {
		h, err := v.History(kr.Kind)
		if err != nil {
			return "", err
		}
		hist = h
		cache[kr.Kind] = hist
	}
	for _, ko := range hist {
		if ko.Changeset != cur.Changeset || ko.Index != cur.Index {
			continue
		}
		kt, err := v.TenantByID(kr.Tenant)
		if err != nil {
			return "", err
		}
		return fmt.Sprintf("warning[%s]: %s %s was rewritten by tenant %s's change to kind %s (by %s, at index %s); this is the first write to it since",
			warnRewrite, kr.Name, cur.Name, kt.Path, kr.Name, v.ActorName(ko.Writer), cur.Index), nil
	}
	return "", nil
}
