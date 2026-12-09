package store

import (
	"errors"
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store/member"
)

// Actors and grants are objects of two seed kinds in the root tenant (foundation slice 1).
// The store reads them whole, to show writers by name and for the authorization hook.

func (v *view) Actors() ([]Actor, error) {
	if err := v.bootstrapped(); err != nil {
		return nil, err
	}
	kr, err := v.currentRev(v.seed.actorKind)
	if err != nil {
		return nil, err
	}
	t, _, err := v.tables(kr)
	if err != nil {
		return nil, err
	}
	objs, err := v.all(kr, fmt.Sprintf(`SELECT %s FROM %s ORDER BY id`, columns(kr), t))
	if err != nil {
		return nil, err
	}
	out := make([]Actor, 0, len(objs))
	for _, o := range objs {
		out = append(out, actorOf(kr, o))
	}
	return out, nil
}

func actorOf(kr kinds.KindRev, o Object) Actor {
	a := Actor{ID: o.ID, State: o.State}
	str := func(name string) string {
		if f, ok := kr.FieldByName(name); ok && o.Fields[f.ID].Str != nil {
			return *o.Fields[f.ID].Str
		}
		return ""
	}
	a.Display, a.Type = str("display"), str("type")
	a.For, _ = ident.Parse(str("for"))
	return a
}

func (v *view) actor(id ident.ID) (Actor, bool) {
	if v.seed == nil {
		return Actor{}, false
	}
	kr, err := v.currentRev(v.seed.actorKind)
	if err != nil {
		return Actor{}, false
	}
	t, _, err := v.tables(kr)
	if err != nil {
		return Actor{}, false
	}
	o, err := v.first(kr, fmt.Sprintf(`SELECT %s FROM %s WHERE id = ?`, columns(kr), t), b(id))
	if err != nil {
		return Actor{}, false
	}
	return actorOf(kr, o), true
}

func (v *view) ActorName(id ident.ID) string {
	if id.IsZero() {
		return ""
	}
	if n, ok := v.names[id]; ok {
		return n
	}
	a, ok := v.actor(id)
	if !ok {
		return id.String()
	}
	n := a.Display
	switch a.Type {
	case kinds.ActorController:
		n = "controller:" + a.Display
	case kinds.ActorNode:
		n = "node:" + a.Display
	case kinds.ActorAgent:
		if p, ok := v.actor(a.For); ok {
			n = p.Display + " via " + a.Display
		}
	}
	if a.State != Live {
		n += " (retired)"
	}
	if v.names == nil {
		v.names = map[ident.ID]string{}
	}
	v.names[id] = n
	return n
}

func (v *view) Grants() ([]Grant, error) {
	if err := v.bootstrapped(); err != nil {
		return nil, err
	}
	kr, err := v.currentRev(v.seed.grantKind)
	if err != nil {
		return nil, err
	}
	t, _, err := v.tables(kr)
	if err != nil {
		return nil, err
	}
	objs, err := v.all(kr, fmt.Sprintf(`SELECT %s FROM %s WHERE state = 0 ORDER BY id`, columns(kr), t))
	if err != nil {
		return nil, err
	}
	str := func(o Object, name string) string {
		if f, ok := kr.FieldByName(name); ok && o.Fields[f.ID].Str != nil {
			return *o.Fields[f.ID].Str
		}
		return ""
	}
	out := make([]Grant, 0, len(objs))
	for _, o := range objs {
		g := Grant{ID: o.ID, Role: str(o, "role")}
		g.Actor, _ = ident.Parse(str(o, "actor"))
		g.Tenant, _ = ident.Parse(str(o, "tenant"))
		out = append(out, g)
	}
	return out, nil
}

func (v *view) Times() (t, running int64, err error) {
	if err := v.bootstrapped(); err != nil {
		return 0, 0, err
	}
	err = v.row(`SELECT time, running FROM store_log ORDER BY idx DESC LIMIT 1`).Scan(&t, &running)
	return t, running, err
}

func (v *view) ClusterVersion() (int, error) {
	if err := v.bootstrapped(); err != nil {
		return 0, err
	}
	var n int
	err := v.row(`SELECT cluster_version FROM store_info WHERE id = 1`).Scan(&n)
	return n, err
}

func (v *view) RunningAt(i rev.Index) (int64, error) {
	var r int64
	err := v.row(`SELECT running FROM store_log WHERE idx = ?`, i.I).Scan(&r)
	if errors.Is(err, ErrNotFound) || errors.Is(err, member.ErrNoRows) {
		return 0, fmt.Errorf("no entry at index %s: %w", i, ErrNotFound)
	}
	return r, err
}
