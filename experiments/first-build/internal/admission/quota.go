package admission

import (
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/diag"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// A memory quota on a tenant (plans/two-tenants.md, decision 12 and slice G4). A tenant
// object's memory is a quota in bytes; 0 is none. It is shared with the quotas below it, as a
// write budget is (budgettree.go): what a quota'd tenant holds is the declared memory of the
// live workloads in it and below it, down to the nearest quota'd tenants, plus those tenants'
// quotas. At plan time, in the turn:
//
//   - Q0201: a changeset that would make the nearest quota'd tenant at or above its own hold
//     more than its quota, and more than it holds now, is refused with the quota, what is held
//     and what the changeset asks. So is a quota set below what its tenant already holds.
//   - Q0202: a child's quota that is more than the nearest quota'd tenant above it has left.
//
// A workload is charged its declared memory whatever its lifecycle or hold; a retiring one is
// not charged. The root is never given a quota: its own tenant object is not read. Nothing is
// checked against what the nodes hold (decision 12).
//
// Reads. Each tenant at or above the changeset's own is read once, up to the root, when the
// changeset changes a workload's memory or a quota; then, only when a quota applies, every
// workload and tenant object below the nearest quota'd tenant, down to the quota'd tenants
// below it, one row each, within the turn's read budget.
//
// The tenant kind is the release's as a whole (kinds.ReleaseReads, "tenant tree resolution"),
// so memory is read by its name, as write_budget is.

// tenantMemory is the tenant kind's quota field.
const tenantMemory = "memory"

// held is what a quota'd tenant holds: the workloads' memory and the quotas below it.
type held struct{ workloads, quotas int64 }

func (h held) total() int64 { return h.workloads + h.quotas }

// memoryTree reads quotas and charges, before or after the changeset in tenant t.
type memoryTree struct {
	v       store.View
	t       store.Tenant
	tk, wk  kinds.KindRev
	wls     map[ident.ID]*pending // workloads the changeset puts or retires in t
	tenants map[ident.ID]*pending // tenant objects the changeset puts in t
	krs     map[ident.ID]kinds.KindRev
}

// overlay is which of the changeset's changes a charge counts.
type overlay struct{ workloads, tenants bool }

func (m *memoryTree) kindRev(id ident.ID) (kinds.KindRev, error) {
	if kr, ok := m.krs[id]; ok {
		return kr, nil
	}
	kr, err := m.v.KindRev(id)
	if err != nil {
		return kinds.KindRev{}, err
	}
	m.krs[id] = kr
	return kr, nil
}

// quotaIn is a tenant object's memory quota.
func quotaIn(kr kinds.KindRev, fields map[kinds.FieldID]kinds.Value) int64 {
	if f, ok := kr.FieldByName(tenantMemory); ok {
		if v := fields[f.ID]; v.Int != nil {
			return *v.Int
		}
	}
	return 0
}

// quota is tenant id's quota, with the changeset's tenant puts when ov.tenants.
func (m *memoryTree) quota(o store.Object, ov overlay) (int64, error) {
	if pd := m.tenants[o.ID]; pd != nil && ov.tenants {
		return quotaIn(pd.kr, pd.vals), nil
	}
	kr, err := m.kindRev(o.KindRev)
	if err != nil {
		return 0, err
	}
	return quotaIn(kr, o.Fields), nil
}

// memoryOf is a workload's declared memory.
func memoryOf(kr kinds.KindRev, fields map[kinds.FieldID]kinds.Value) int64 {
	if f, ok := kr.FieldByName(kinds.WorkloadMemory.Name); ok {
		if v := fields[f.ID]; v.Int != nil {
			return *v.Int
		}
	}
	return 0
}

// charge is what tenant y holds: its workloads and those below it, down to the quota'd
// tenants below it, whose quotas it holds instead.
func (m *memoryTree) charge(y ident.ID, ov overlay) (held, error) {
	var h held
	wls, err := store.ListAll(m.v, y, m.wk.Kind)
	if err != nil {
		return h, err
	}
	for _, o := range wls {
		if o.State != store.Live || (y == m.t.ID && ov.workloads && m.wls[o.ID] != nil) {
			continue
		}
		kr, err := m.kindRev(o.KindRev)
		if err != nil {
			return h, err
		}
		h.workloads += view.FInt(kr, o, kinds.WorkloadMemory)
	}
	if y == m.t.ID && ov.workloads {
		for _, pd := range m.wls {
			if pd.row.Op != entry.Retire {
				h.workloads += memoryOf(pd.kr, pd.vals)
			}
		}
	}
	kids, err := store.ListAll(m.v, y, m.tk.Kind)
	if err != nil {
		return h, err
	}
	if y == m.t.ID && ov.tenants {
		for _, pd := range m.tenants {
			if pd.row.Op == entry.Insert {
				kids = append(kids, pd.object())
			}
		}
	}
	for _, k := range kids {
		if k.ID == y || k.State != store.Live {
			continue
		}
		q, err := m.quota(k, ov)
		if err != nil {
			return h, err
		}
		if q > 0 {
			h.quotas += q
			continue
		}
		below, err := m.charge(k.ID, ov)
		if err != nil {
			return h, err
		}
		h.workloads += below.workloads
		h.quotas += below.quotas
	}
	return h, nil
}

// checkMemory refuses what passes a memory quota, and adds to lines what plan prints under a
// workload whose memory a quota counts and under a tenant given a quota.
func checkMemory(v store.View, t store.Tenant, rr *refResolver, objs []*pending, lines map[string][]string, add func(kinds.Rejection)) error {
	m := &memoryTree{v: v, t: t, wls: map[ident.ID]*pending{}, tenants: map[ident.ID]*pending{}, krs: map[ident.ID]kinds.KindRev{}}
	var changed, quotas []*pending // workloads whose memory changes, tenants whose quota does, in the changeset's order
	for _, pd := range objs {
		if pd.newKR != nil {
			continue
		}
		switch pd.kr.Name {
		case "workload":
			f, ok := pd.kr.FieldByName(kinds.WorkloadMemory.Name)
			if !ok {
				continue
			}
			_, set := pd.row.Set[f.ID]
			if pd.row.Op == entry.Insert || pd.row.Op == entry.Retire || (pd.row.Op == entry.Update && set) {
				m.wls[pd.row.ID] = pd
				changed = append(changed, pd)
			}
		case "tenant":
			f, ok := pd.kr.FieldByName(tenantMemory)
			if !ok || pd.row.ID == rr.root.ID || (pd.row.Op != entry.Insert && pd.row.Op != entry.Update) {
				continue
			}
			if _, set := pd.row.Set[f.ID]; set && (pd.row.Op == entry.Update || quotaIn(pd.kr, pd.vals) > 0) {
				m.tenants[pd.row.ID] = pd
				quotas = append(quotas, pd)
			}
		}
	}
	if len(changed) == 0 && len(m.tenants) == 0 {
		return nil
	}
	var err error
	if m.tk, err = v.Kind(rr.root.ID, "tenant"); err != nil {
		return err
	}
	if m.wk, err = v.Kind(rr.root.ID, "workload"); err != nil {
		return err
	}
	// The nearest quota'd tenant at or above t; the root holds none.
	chain, err := rr.above()
	if err != nil {
		return err
	}
	var top store.Tenant
	var limit int64
	for _, y := range append([]store.Tenant{t}, chain...) {
		if y.ID == rr.root.ID {
			break
		}
		o, err := v.ObjectByID(y.ID)
		if err != nil {
			return err
		}
		if limit, err = m.quota(o, overlay{}); err != nil {
			return err
		}
		if limit > 0 {
			top = y
			break
		}
	}

	// Each tenant given a quota holds no more than it.
	refused := false
	for _, pd := range quotas {
		q := quotaIn(pd.kr, pd.vals)
		if q == 0 {
			continue
		}
		h := held{}
		if pd.row.Op == entry.Update {
			if h, err = m.charge(pd.row.ID, overlay{}); err != nil {
				return err
			}
		}
		child := childPath(t, pd.row.Name)
		if h.total() > q {
			add(kinds.Rejection{Code: CodeMemoryQuota, Object: pd.row.Name, Field: tenantMemory,
				Message: fmt.Sprintf("tenant %s would have a memory quota of %s, and %s", child, diag.Bytes(q), holdsText(h))})
			refused = true
			continue
		}
		key := "tenant/" + pd.row.Name
		lines[key] = append(lines[key], fmt.Sprintf("memory quota %s: %s", diag.Bytes(q), holdsText(h)))
	}
	if top.ID.IsZero() || refused {
		return nil
	}

	// The nearest quota'd tenant above: the workloads' change first, then the quotas'.
	before, err := m.charge(top.ID, overlay{})
	if err != nil {
		return err
	}
	afterW, err := m.charge(top.ID, overlay{workloads: true})
	if err != nil {
		return err
	}
	if afterW.total() > limit && afterW.total() > before.total() {
		object := "workload"
		for _, pd := range changed {
			if pd.row.Op != entry.Retire {
				object = pd.row.Name
				break
			}
		}
		add(kinds.Rejection{Code: CodeMemoryQuota, Object: object, Field: "memory",
			Message: fmt.Sprintf("tenant %s has a memory quota of %s: %s, and this changeset asks %s more",
				top.Path, diag.Bytes(limit), holdsText(before), diag.Bytes(afterW.total()-before.total())),
			Help: "lower a workload's memory, delete one, or ask whoever writes tenant " + top.Path + "'s object for a larger quota"})
		return nil
	}
	after, err := m.charge(top.ID, overlay{workloads: true, tenants: true})
	if err != nil {
		return err
	}
	if after.total() > limit && after.total() > afterW.total() {
		// One refusal, on the first quota the changeset sets: the figures are top's.
		pd := quotas[0]
		q := quotaIn(pd.kr, pd.vals)
		msg := fmt.Sprintf("tenant %s would be given a memory quota of %s, and tenant %s has %s left of its quota of %s: %s",
			childPath(t, pd.row.Name), diag.Bytes(q), top.Path, diag.Bytes(max(0, limit-(after.total()-q))), diag.Bytes(limit), holdsText(before))
		if q == 0 {
			msg = fmt.Sprintf("tenant %s's memory quota would be removed, and tenant %s would then hold %s of its quota of %s",
				childPath(t, pd.row.Name), top.Path, diag.Bytes(after.total()), diag.Bytes(limit))
		}
		add(kinds.Rejection{Code: CodeMemoryParent, Object: pd.row.Name, Field: tenantMemory, Message: msg,
			Help: "give tenant " + childPath(t, pd.row.Name) + " a smaller quota, or ask whoever writes tenant " + top.Path + "'s object for a larger one"})
		return nil
	}
	for _, pd := range changed {
		if pd.row.Op == entry.Retire {
			continue
		}
		key := "workload/" + pd.row.Name
		lines[key] = append(lines[key], fmt.Sprintf("memory quota: tenant %s holds %s of its %s after this changeset", top.Path, diag.Bytes(after.total()), diag.Bytes(limit)))
	}
	return nil
}

// holdsText says what a quota'd tenant holds.
func holdsText(h held) string {
	if h.quotas == 0 {
		return fmt.Sprintf("its workloads hold %s", diag.Bytes(h.workloads))
	}
	return fmt.Sprintf("its workloads hold %s and the quotas of the tenants below it %s", diag.Bytes(h.workloads), diag.Bytes(h.quotas))
}

// MemoryQuota is tenant t's memory quota and what it holds of it, charged as checkMemory
// charges it before a changeset: the declared memory of the live workloads in t and below it,
// down to the quota'd tenants below it, and those tenants' quotas (below). quota 0 is none,
// and then nothing is read past t's own object. The root has none. `nextgen usage` prints it
// (internal/api, usage.go).
func MemoryQuota(v store.View, t store.Tenant) (quota, workloads, below int64, err error) {
	if t.Parent == t.ID {
		return 0, 0, 0, nil // the root
	}
	o, err := v.ObjectByID(t.ID)
	if err != nil {
		return 0, 0, 0, err
	}
	root, err := v.Tenant(kinds.RootTenant)
	if err != nil {
		return 0, 0, 0, err
	}
	m := &memoryTree{v: v, t: t, wls: map[ident.ID]*pending{}, tenants: map[ident.ID]*pending{}, krs: map[ident.ID]kinds.KindRev{}}
	if quota, err = m.quota(o, overlay{}); err != nil || quota == 0 {
		return 0, 0, 0, err
	}
	if m.tk, err = v.Kind(root.ID, "tenant"); err != nil {
		return 0, 0, 0, err
	}
	if m.wk, err = v.Kind(root.ID, "workload"); err != nil {
		return 0, 0, 0, err
	}
	h, err := m.charge(t.ID, overlay{})
	if err != nil {
		return 0, 0, 0, err
	}
	return quota, h.workloads, h.quotas, nil
}
