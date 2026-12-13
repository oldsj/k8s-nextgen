package admission

import (
	"errors"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// Controller declarations in admission (ADR 0030; plans/controllers.md, slice 2). A
// declaration is an object of the seed kind `controller` in the root tenant. Admission reads
// it for two checks on every decision, in commit order: the rows are of kinds the controller
// declared it writes (D0108), and a controller that runs on the runtime records a cause that
// can be (D0109). It also checks a put of a declaration: a cycle (P0801), a name that does
// not exist (P0802), and then refuses it, because only the release registers one (P0803).

// More decision rejection codes.
const (
	CodeUndeclaredWrite = "D0108" // a row of a kind the controller did not declare it writes
	CodeCause           = "D0109" // no cause from a declared controller, or one that cannot be
)

// StoredDeclaration is a controller's declaration as the store holds it.
type StoredDeclaration struct {
	kinds.Declaration
	ID  ident.ID
	Rev rev.Revision // the declaration's revision: what a decision records
}

// Declarations lists the declarations in the root tenant, by name.
func Declarations(v store.View) ([]StoredDeclaration, error) {
	root, err := v.Tenant(kinds.RootTenant)
	if err != nil {
		return nil, err
	}
	kr, err := v.Kind(root.ID, "controller")
	if errors.Is(err, store.ErrNotFound) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var out []StoredDeclaration
	var after store.Position
	for {
		objs, next, err := v.List(root.ID, kr.Kind, after, 0)
		if err != nil {
			return nil, err
		}
		for _, o := range objs {
			if o.State != store.Live {
				continue
			}
			d, err := storedDeclaration(v, o)
			if err != nil {
				return nil, err
			}
			out = append(out, d)
		}
		if next.Done() {
			return out, nil
		}
		after = next
	}
}

func storedDeclaration(v store.View, o store.Object) (StoredDeclaration, error) {
	okr, err := v.KindRev(o.KindRev)
	if err != nil {
		return StoredDeclaration{}, err
	}
	d, err := kinds.ParseDeclaration(okr, o.Name, o.Fields)
	return StoredDeclaration{Declaration: d, ID: o.ID, Rev: o.Rev}, err
}

// Declaration is the declaration of one controller, named "controller:instances" or
// "instances". ok is false when the store holds none for it.
func Declaration(v store.View, controller string) (StoredDeclaration, bool, error) {
	root, err := v.Tenant(kinds.RootTenant)
	if err != nil {
		return StoredDeclaration{}, false, err
	}
	kr, err := v.Kind(root.ID, "controller")
	if errors.Is(err, store.ErrNotFound) {
		return StoredDeclaration{}, false, nil
	}
	if err != nil {
		return StoredDeclaration{}, false, err
	}
	o, err := v.Object(root.ID, kr.Kind, strings.TrimPrefix(controller, "controller:"))
	if errors.Is(err, store.ErrNotFound) {
		return StoredDeclaration{}, false, nil
	}
	if err != nil {
		return StoredDeclaration{}, false, err
	}
	d, err := storedDeclaration(v, o)
	return d, err == nil, err
}

// rootKinds finds a kind by name in the root tenant: what a declaration's names are checked
// against.
func rootKinds(v store.View, root ident.ID) func(string) (kinds.KindRev, bool) {
	return func(name string) (kinds.KindRev, bool) {
		kr, err := v.Kind(root, name)
		return kr, err == nil
	}
}

// CheckStored checks the stored declarations against the stored kinds, and for a cycle: the
// check a start runs before any controller does.
func CheckStored(v store.View) ([]kinds.Rejection, error) {
	root, err := v.Tenant(kinds.RootTenant)
	if err != nil {
		return nil, err
	}
	stored, err := Declarations(v)
	if err != nil {
		return nil, err
	}
	var ds []kinds.Declaration
	for _, s := range stored {
		ds = append(ds, s.Declaration)
	}
	return kinds.CheckDeclarations(ds, rootKinds(v, root.ID), ""), nil
}

// checkControllers checks each `controller` object a changeset writes. A put is checked with
// the stored declarations as registration checks it, so a person can see what a declaration
// would be refused for. One with no fault is refused too: only the release registers a
// declaration, and extensions are not built.
func (a *Admitter) checkControllers(v store.View, root store.Tenant, objs []*pending, add func(kinds.Rejection)) error {
	checkShapes10(root, objs, add) // release 10's shapes, declared and not built (shapes10.go)
	checkShapes11(root, objs, add) // release 11's shapes, declared and not built (shapes11.go)
	checkShapes12(root, objs, add) // release 12's shapes, declared and not built (shapes12.go)
	var stored []StoredDeclaration
	for _, pd := range objs {
		if pd.newKR != nil || pd.kr.Name != "controller" || pd.kr.Tenant != root.ID {
			continue
		}
		name := pd.row.Name
		if pd.row.Op == entry.Retire {
			add(kinds.Rejection{Code: kinds.CodeDeclPerson, Object: name, Message: "a controller's declaration is removed only by a release"})
			continue
		}
		d, err := kinds.ParseDeclaration(pd.kr, name, pd.vals)
		if err != nil {
			return err
		}
		if stored == nil {
			if stored, err = Declarations(v); err != nil {
				return err
			}
		}
		set := []kinds.Declaration{d}
		for _, s := range stored {
			if s.Name != name {
				set = append(set, s.Declaration)
			}
		}
		rej := kinds.CheckDeclarations(set, rootKinds(v, root.ID), name)
		for _, r := range rej {
			add(r)
		}
		if len(rej) == 0 {
			add(kinds.Rejection{Code: kinds.CodeDeclPerson, Object: name,
				Message: "the declaration checks, and is refused: only the release registers a controller, and extensions are not built"})
		}
	}
	return nil
}

// checkDeclared checks a decision against its controller's declaration, in commit order.
func checkDeclared(v store.View, controller string, d Decision, bad func(code, object, format string, args ...any)) error {
	decl, ok, err := Declaration(v, controller)
	if err != nil || !ok {
		return err
	}
	for _, r := range d.Rows {
		if entry.Op(r.Op) == entry.Tombstone {
			continue // only controller:retirement writes one, of its target (decideTombstone)
		}
		if !contains(decl.Writes, r.Kind) {
			bad(CodeUndeclaredWrite, r.Name, "%s did not declare that it writes %s; its declaration lists %s", controller, r.Kind, listOr(decl.Writes))
		}
	}
	if decl.Runs != kinds.RunsRuntime {
		return nil
	}
	switch {
	case d.Trigger == nil:
		bad(CodeCause, "", "%s runs on the runtime, and its decision records no cause", controller)
	case !d.Trigger.Valid():
		bad(CodeCause, "", "the decision's trigger %q is not one a controller is invoked by, or lacks what it names", d.Trigger.Kind)
	case d.ReadAt.IsZero() || d.ReadAt.Compare(v.Index()) > 0:
		bad(CodeCause, "", "the decision says it was read at index %s; the store is at %s", d.ReadAt, v.Index())
	case d.Trigger.Kind == entry.TriggerChange && d.Trigger.Index.Compare(v.Index()) > 0:
		bad(CodeCause, "", "the decision's trigger is a change at index %s; the store is at %s", d.Trigger.Index, v.Index())
	case d.Trigger.Kind == entry.TriggerChange && d.ReadAt.Compare(d.Trigger.Index) < 0:
		bad(CodeCause, "", "the decision was read at index %s, before the change at %s that it says invoked it", d.ReadAt, d.Trigger.Index)
	case d.DeclRev != decl.Rev:
		bad(CodeCause, "", "the decision names revision %s of %s's declaration; the current one is %s", d.DeclRev, controller, decl.Rev)
	}
	return nil
}

func contains(xs []string, s string) bool {
	for _, x := range xs {
		if x == s {
			return true
		}
	}
	return false
}

func listOr(xs []string) string {
	if len(xs) == 0 {
		return "no kind"
	}
	return strings.Join(xs, ", ")
}
