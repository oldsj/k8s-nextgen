package view

import (
	"github.com/oldsj/k8s-nextgen/internal/evidence"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// Placements answers evidence's questions about where instances are placed, from one view.
type Placements struct {
	V store.View
	K Kinds
}

func (p Placements) Placement(id ident.ID) evidence.Placement {
	in, err := p.V.ObjectByID(id)
	if err != nil || in.Kind != p.K.Instance.Kind {
		return evidence.Placement{}
	}
	pl := evidence.Placement{OK: true, Node: Str(p.K.Instance, in, "node"), Generation: Int(p.K.Instance, in, "generation")}
	switch Str(p.K.Instance, in, "state") {
	case "stopped", "done":
		pl.Retired = true
	}
	if in.State == store.Retired {
		pl.Retired = true
	}
	w, err := p.V.ObjectByID(ID(p.K.Instance, in, "workload"))
	switch {
	case err != nil || w.State == store.Retired:
		pl.Retired = true
	case w.State == store.Retiring:
		pl.Retiring = true
	}
	return pl
}

func (p Placements) Placed(node string) []evidence.Placed {
	insts, err := p.V.ByIndex(p.K.Instance.Kind, kinds.StrValue(node))
	if err != nil {
		return nil
	}
	var out []evidence.Placed
	for _, in := range insts {
		if in.State != store.Live || Str(p.K.Instance, in, "state") != "placed" {
			continue
		}
		w, err := p.V.ObjectByID(ID(p.K.Instance, in, "workload"))
		if err != nil || w.State == store.Retired {
			continue
		}
		out = append(out, evidence.Placed{Instance: in.ID, Generation: Int(p.K.Instance, in, "generation"), Retiring: w.State == store.Retiring})
	}
	return out
}
