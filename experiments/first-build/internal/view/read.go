// Package view reads the store the way the control plane's own parts need it: a workload's
// instance, placement and outcome, a node's assignment set, a node's recorded session, and
// the view `nextgen view` prints. It reads only; controllers decide and admission writes.
package view

import (
	"encoding/json"
	"errors"
	"slices"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// Kinds are the kind revisions the control plane reads, resolved once in the root tenant.
type Kinds struct {
	Root                                                                   ident.ID
	Tenant, Workload, Instance, Placement, Outcome, NodeSession, Diagnosis kinds.KindRev
}

func LoadKinds(v store.View) (Kinds, error) {
	root, err := v.Tenant(kinds.RootTenant)
	if err != nil {
		return Kinds{}, err
	}
	k := Kinds{Root: root.ID}
	for name, p := range map[string]*kinds.KindRev{"tenant": &k.Tenant, "workload": &k.Workload, "instance": &k.Instance,
		"placement": &k.Placement, "outcome": &k.Outcome, "node_session": &k.NodeSession, "diagnosis": &k.Diagnosis} {
		kr, err := v.Kind(root.ID, name)
		if err != nil {
			return Kinds{}, err
		}
		*p = kr
	}
	return k, nil
}

// Str is a string, enum or reference field's value, or "".
func Str(kr kinds.KindRev, o store.Object, name string) string {
	f, ok := kr.FieldByName(name)
	if !ok {
		return ""
	}
	if v := o.Fields[f.ID]; v.Str != nil {
		return *v.Str
	}
	return ""
}

// Int is an int or quantity field's value, or 0.
func Int(kr kinds.KindRev, o store.Object, name string) int64 {
	f, ok := kr.FieldByName(name)
	if !ok {
		return 0
	}
	if v := o.Fields[f.ID]; v.Int != nil {
		return *v.Int
	}
	return 0
}

// Has says whether a field holds a value.
func Has(kr kinds.KindRev, o store.Object, name string) bool {
	f, ok := kr.FieldByName(name)
	if !ok {
		return false
	}
	v, ok := o.Fields[f.ID]
	return ok && !v.Absent && (v.Int != nil || v.Str != nil || v.JSON != nil)
}

// JSON decodes a list or map field into out.
func JSON(kr kinds.KindRev, o store.Object, name string, out any) {
	f, ok := kr.FieldByName(name)
	if !ok {
		return
	}
	if v := o.Fields[f.ID]; v.JSON != nil {
		json.Unmarshal(v.JSON, out)
	}
}

// ID is a field holding an identity as text.
func ID(kr kinds.KindRev, o store.Object, name string) ident.ID {
	id, _ := ident.Parse(Str(kr, o, name))
	return id
}

// Tenants lists every tenant, the root first, by walking tenant objects down from the root.
func Tenants(v store.View, k Kinds) ([]store.Tenant, error) {
	root, err := v.TenantByID(k.Root)
	if err != nil {
		return nil, err
	}
	out := []store.Tenant{root}
	for i := 0; i < len(out); i++ {
		after := ""
		for {
			objs, err := v.List(out[i].ID, k.Tenant.Kind, after, 0)
			if err != nil {
				return nil, err
			}
			for _, o := range objs {
				if o.State != store.Live || o.ID == out[i].ID {
					continue
				}
				t, err := v.Tenant(out[i].Path + "/" + o.Name)
				if err != nil {
					continue
				}
				out = append(out, t)
			}
			if len(objs) < 1000 {
				break
			}
			after = objs[len(objs)-1].Name
		}
	}
	return out, nil
}

// Workloads lists every workload not yet retired, in every tenant.
func Workloads(v store.View, k Kinds) ([]store.Object, error) {
	ts, err := Tenants(v, k)
	if err != nil {
		return nil, err
	}
	var out []store.Object
	for _, t := range ts {
		after := ""
		for {
			objs, err := v.List(t.ID, k.Workload.Kind, after, 0)
			if err != nil {
				return nil, err
			}
			for _, o := range objs {
				if o.State != store.Retired {
					out = append(out, o)
				}
			}
			if len(objs) < 1000 {
				break
			}
			after = objs[len(objs)-1].Name
		}
	}
	return out, nil
}

// InstanceOf is the workload's one instance (stage 2 runs one per workload), if placed yet.
func InstanceOf(v store.View, k Kinds, workload ident.ID) (store.Object, bool, error) {
	objs, err := v.Belonging(workload, k.Instance.Kind)
	if err != nil {
		return store.Object{}, false, err
	}
	for _, o := range objs {
		if o.State != store.Retired {
			return o, true, nil
		}
	}
	return store.Object{}, false, nil
}

// CurrentOutcome is the outcome of the changeset that wrote the object's current revision.
func CurrentOutcome(v store.View, k Kinds, o store.Object) (store.Object, bool, error) {
	if o.Changeset.IsZero() {
		return store.Object{}, false, nil
	}
	outs, err := v.Outcomes(o.Changeset)
	if err != nil {
		return store.Object{}, false, err
	}
	for _, x := range outs {
		if ID(k.Outcome, x, "target") == o.ID {
			return x, true, nil
		}
	}
	return store.Object{}, false, nil
}

// NodeSession is a node's recorded session: its current agent incarnation.
type NodeSession struct {
	Object      store.Object
	Incarnation ident.ID
	Replaced    []string
	Agent       string
}

func ReadNodeSession(v store.View, k Kinds, node string) (NodeSession, bool, error) {
	o, err := v.Object(k.Root, k.NodeSession.Kind, node)
	if errors.Is(err, store.ErrNotFound) {
		return NodeSession{}, false, nil
	}
	if err != nil {
		return NodeSession{}, false, err
	}
	ns := NodeSession{Object: o, Incarnation: ID(k.NodeSession, o, "incarnation"), Agent: Str(k.NodeSession, o, "agent")}
	JSON(k.NodeSession, o, "replaced", &ns.Replaced)
	return ns, true, nil
}

// NodeSessions lists every node's recorded session.
func NodeSessions(v store.View, k Kinds) ([]NodeSession, error) {
	var out []NodeSession
	after := ""
	for {
		objs, err := v.List(k.Root, k.NodeSession.Kind, after, 0)
		if err != nil {
			return nil, err
		}
		for _, o := range objs {
			if o.State != store.Live {
				continue
			}
			ns := NodeSession{Object: o, Incarnation: ID(k.NodeSession, o, "incarnation"), Agent: Str(k.NodeSession, o, "agent")}
			JSON(k.NodeSession, o, "replaced", &ns.Replaced)
			out = append(out, ns)
		}
		if len(objs) < 1000 {
			return out, nil
		}
		after = objs[len(objs)-1].Name
	}
}

// Assignments is the node's assignment set: every instance placed on it, at its current
// generation, whose workload is live. A retiring workload's instance leaves the set, which is
// how the node is told to stop it.
func Assignments(v store.View, k Kinds, node string) ([]nodeproto.Assignment, error) {
	insts, err := v.ByIndex(k.Instance.Kind, kinds.StrValue(node))
	if err != nil {
		return nil, err
	}
	out := []nodeproto.Assignment{}
	for _, in := range insts {
		if in.State != store.Live || Str(k.Instance, in, "state") != "placed" {
			continue
		}
		w, err := v.ObjectByID(ID(k.Instance, in, "workload"))
		if err != nil || w.State != store.Live {
			continue
		}
		p, err := v.ObjectByID(ID(k.Instance, in, "placement"))
		if err != nil {
			continue
		}
		out = append(out, assignment(k, w, in, p))
	}
	slices.SortFunc(out, func(a, b nodeproto.Assignment) int { return strings.Compare(a.Name, b.Name) })
	return out, nil
}

func assignment(k Kinds, w, in, p store.Object) nodeproto.Assignment {
	a := nodeproto.Assignment{
		Instance: in.ID, Name: in.Name, Workload: w.ID, WorkloadName: w.Name,
		Generation: Int(k.Instance, in, "generation"), Placement: p.ID,
		Image: Str(k.Placement, p, "image"), Memory: Int(k.Placement, p, "memory"),
		Lifecycle: Str(k.Placement, p, "lifecycle"), Env: map[string]string{}, Command: []string{},
		ReadyWithinMs: Int(k.Workload, w, "ready_within"), StopGraceMs: Int(k.Workload, w, "stop_grace"),
	}
	JSON(k.Placement, p, "command", &a.Command)
	JSON(k.Placement, p, "env", &a.Env)
	if Has(k.Placement, p, "port") {
		port := int(Int(k.Placement, p, "port"))
		a.Port = &port
	}
	return a
}

// Diagnoses lists a workload's diagnoses, oldest first.
func Diagnoses(v store.View, k Kinds, workload ident.ID) ([]store.Object, error) {
	objs, err := v.Belonging(workload, k.Diagnosis.Kind)
	if err != nil {
		return nil, err
	}
	slices.SortFunc(objs, func(a, b store.Object) int { return a.ID.Compare(b.ID) })
	return objs, nil
}

// OpenDiagnosis is the workload's open diagnosis, if any. There is at most one.
func OpenDiagnosis(v store.View, k Kinds, workload ident.ID) (store.Object, bool, error) {
	ds, err := Diagnoses(v, k, workload)
	if err != nil {
		return store.Object{}, false, err
	}
	for i := len(ds) - 1; i >= 0; i-- {
		if Str(k.Diagnosis, ds[i], "state") == "open" {
			return ds[i], true, nil
		}
	}
	return store.Object{}, false, nil
}

// Facts are a diagnosis's stored facts.
func Facts(k Kinds, o store.Object) map[string]string {
	m := map[string]string{}
	JSON(k.Diagnosis, o, "facts", &m)
	return m
}

// Named gives an object's fields by name.
func Named(kr kinds.KindRev, o store.Object) map[string]kinds.Value {
	m := map[string]kinds.Value{}
	for _, f := range kr.Fields {
		if v, ok := o.Fields[f.ID]; ok {
			m[f.Name] = v
		}
	}
	return m
}
