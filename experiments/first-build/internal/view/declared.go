package view

import (
	"sync"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// Declared is the view one invocation of a controller reads through (ADR 0030;
// plans/controllers.md, slice 2). It gives the controller the fields its declaration lists.
// Every other field of every object it returns reads as absent, and a read of one is kept as
// a violation: the runtime then fails the invocation (C0101) and proposes nothing.
//
// The check is on fields. An object of a kind the declaration does not name comes back with
// every field left out, so its existence and its state can still be read: a list of what
// belongs to an object, or of what refers to it, holds rows of kinds the reader does not use.
// Whether a row marked as the controller's own was written by it is not checked here.
type Declared struct {
	store.View
	decl kinds.Declaration

	mu         sync.Mutex
	violations []string
	seen       map[string]bool
	closed     sync.Once
	kindOf     map[ident.ID]kinds.KindRev
}

// NewDeclared wraps v for one invocation of the controller that declared decl.
func NewDeclared(v store.View, decl kinds.Declaration) *Declared {
	return &Declared{View: v, decl: decl, seen: map[string]bool{}, kindOf: map[ident.ID]kinds.KindRev{}}
}

// Violations lists the fields read outside the declaration, as "kind.field", once each.
func (d *Declared) Violations() []string {
	d.mu.Lock()
	defer d.mu.Unlock()
	return append([]string(nil), d.violations...)
}

// Misread records a read outside the declaration that is not a field of a row: an
// observation the controller did not declare.
func (d *Declared) Misread(kind, name string) { d.hit(kind, name) }

func (d *Declared) hit(kind, field string) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if k := kind + "." + field; !d.seen[k] {
		d.seen[k] = true
		d.violations = append(d.violations, k)
	}
}

// Close may be called more than once: the runtime closes the view before a decision waits.
func (d *Declared) Close() error {
	var err error
	d.closed.Do(func() { err = d.View.Close() })
	return err
}

// trim leaves out of o every field the declaration does not list.
func (d *Declared) trim(o store.Object) store.Object {
	if o.KindRev.IsZero() {
		return o
	}
	d.mu.Lock()
	kr, ok := d.kindOf[o.KindRev]
	d.mu.Unlock()
	if !ok {
		var err error
		if kr, err = d.View.KindRev(o.KindRev); err != nil {
			return o
		}
		d.mu.Lock()
		d.kindOf[o.KindRev] = kr
		d.mu.Unlock()
	}
	declared := kr.Class == kinds.Declared
	fields := make(map[kinds.FieldID]kinds.Value, len(kr.Fields))
	for id, v := range o.Fields {
		fields[id] = v
	}
	for _, f := range kr.Fields {
		if !d.decl.ReadsField(kr.Name, f.Name, declared) {
			fields[f.ID] = kinds.Undeclared(&kinds.Trap{Kind: kr.Name, Field: f.Name, Hit: d.hit})
		}
	}
	o.Fields = fields
	return o
}

func (d *Declared) trimAll(os []store.Object, err error) ([]store.Object, error) {
	for i := range os {
		os[i] = d.trim(os[i])
	}
	return os, err
}

func (d *Declared) ObjectByID(id ident.ID) (store.Object, error) {
	o, err := d.View.ObjectByID(id)
	return d.trim(o), err
}

func (d *Declared) Object(tenant, kind ident.ID, name string) (store.Object, error) {
	o, err := d.View.Object(tenant, kind, name)
	return d.trim(o), err
}

func (d *Declared) AsOf(at rev.Index, id ident.ID) (store.Object, error) {
	o, err := d.View.AsOf(at, id)
	return d.trim(o), err
}

func (d *Declared) ObjectAsOf(at rev.Index, tenant, kind ident.ID, name string) (store.Object, error) {
	o, err := d.View.ObjectAsOf(at, tenant, kind, name)
	return d.trim(o), err
}

func (d *Declared) ListAsOf(at rev.Index, tenant, kind ident.ID, from store.Position, limit int) ([]store.Object, store.Position, error) {
	os, next, err := d.View.ListAsOf(at, tenant, kind, from, limit)
	os, err = d.trimAll(os, err)
	return os, next, err
}

func (d *Declared) List(tenant, kind ident.ID, from store.Position, limit int) ([]store.Object, store.Position, error) {
	os, next, err := d.View.List(tenant, kind, from, limit)
	os, err = d.trimAll(os, err)
	return os, next, err
}

func (d *Declared) Referrers(target ident.ID) ([]store.Referrer, error) {
	rs, err := d.View.Referrers(target)
	for i := range rs {
		rs[i].From = d.trim(rs[i].From)
	}
	return rs, err
}

func (d *Declared) Outcomes(changeset ident.ID) ([]store.Object, error) {
	return d.trimAll(d.View.Outcomes(changeset))
}

func (d *Declared) History(id ident.ID) ([]store.Object, error) {
	return d.trimAll(d.View.History(id))
}

func (d *Declared) Belonging(target, kind ident.ID) ([]store.Object, error) {
	return d.trimAll(d.View.Belonging(target, kind))
}

func (d *Declared) Retiring() ([]store.Object, error) { return d.trimAll(d.View.Retiring()) }

func (d *Declared) ByIndex(kind ident.ID, v kinds.Value) ([]store.Object, error) {
	return d.trimAll(d.View.ByIndex(kind, v))
}

func (d *Declared) Where(kind ident.ID, field string, v kinds.Value) ([]store.Object, error) {
	return d.trimAll(d.View.Where(kind, field, v))
}
