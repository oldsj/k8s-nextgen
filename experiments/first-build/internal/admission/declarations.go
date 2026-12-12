package admission

import (
	"fmt"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// CodeDeclarations refuses a store whose controller declarations this release does not bring
// forward (plans/controllers.md, slice 5, fix round; plans/carry-forward.md, "Build log:
// controller declarations").
const CodeDeclarations = "P0522"

// planDeclarations compares the stored controller declarations with this release's
// (kinds.PlanDeclarations). A declaration is written by the bootstrap and by a finalize entry,
// and by nothing else: a person may not change one (P0803). For a store an older release made,
// the finalize entry writes this release's declaration for each seeded controller whose stored
// one differs or is missing, and retires each one this release no longer seeds, in the same
// entry as the kinds, so the controllers start on exactly the declarations a fresh store of
// this release holds. Three cases are refused instead, before the entry is built, so nothing is
// written and the release that made the store still opens it:
//
//   - the store is at this release's version: another build of the release made it, and a
//     finalize entry only raises the cluster version;
//   - a controller that this release retires, or whose declaration no longer writes a kind,
//     made decisions in this store that wrote rows of that kind: those rows would be left with
//     no controller that may change or end them, which a fresh store never holds;
//   - this release's declarations do not check against the kinds the store holds after the
//     entry (kinds.CheckDeclarations), which the controllers check at their start.
//
// It is asked last, after every other refusal, so that an older store is still refused for
// the reason it was refused for before. stored holds the root tenant's kinds after the plan's
// kind steps, by name.
func (p *ReleasePlan) planDeclarations(v store.View, actors map[string]ident.ID, stored map[string]kinds.KindRev) error {
	byName := map[string]kinds.Declaration{}
	if !p.ctlKR.ID.IsZero() {
		for after := (store.Position{}); ; {
			objs, next, err := v.List(p.root, p.ctlKR.Kind, after, 0)
			if err != nil {
				return err
			}
			for _, o := range objs {
				if o.State != store.Live {
					continue
				}
				d, err := storedDeclaration(v, o) // controllers.go
				if err != nil {
					return err
				}
				byName[o.Name] = d.Declaration
				p.declObjs[o.Name] = o
			}
			if next.Done() {
				break
			}
			after = next
		}
	}
	steps := kinds.PlanDeclarations(byName)
	if len(steps) == 0 {
		return nil
	}
	var names []string
	if p.From == p.To {
		for _, st := range steps {
			names = append(names, st.Name)
			switch st.Op {
			case kinds.DeclAdd:
				p.Declarations = append(p.Declarations, fmt.Sprintf("controller %s: the store holds no declaration for it", st.Name))
			case kinds.DeclChange:
				p.Declarations = append(p.Declarations, fmt.Sprintf("controller %s: its stored declaration differs from this release's in %s", st.Name, strings.Join(st.Differ, ", ")))
			default:
				p.Declarations = append(p.Declarations, fmt.Sprintf("controller %s: the store holds a declaration for it, and this build does not seed it", st.Name))
			}
		}
		p.Refusal = fmt.Errorf("this store was made by another build of release %d: the stored declarations of %d controllers differ from this build's (%s): %s; start it with the build that made it, or start this build on a new directory",
			p.To, len(names), CodeDeclarations, strings.Join(names, ", "))
		return nil
	}
	// The rows a controller's declaration would no longer let it write.
	var why string
	for _, st := range steps {
		for _, k := range st.Unwritten {
			id, ok := actors[st.Name]
			if !ok {
				continue
			}
			ds, err := v.Decisions(rev.Index{}, store.DecisionFilter{Controller: id, Kind: k}, 1)
			if err != nil {
				return err
			}
			if len(ds) == 0 {
				continue
			}
			what := "its declaration no longer writes " + k
			if st.Op == kinds.DeclRetire {
				what = "this release no longer seeds it"
			}
			names = append(names, st.Name)
			p.Declarations = append(p.Declarations, fmt.Sprintf("controller %s: %s, and its decision at index %s wrote a %s row: such rows would be left with no controller that may change or end them",
				st.Name, what, ds[0].Index, k))
			if why == "" {
				why = fmt.Sprintf("controller %s wrote %s rows that no controller of this release may change or end", st.Name, k)
			}
			break
		}
	}
	// This release's declarations against the kinds the store holds after the entry.
	if len(names) == 0 {
		ds := kinds.SeedDeclarations()
		kind := func(name string) (kinds.KindRev, bool) { kr, ok := stored[name]; return kr, ok }
		seen := map[string]bool{}
		for _, r := range kinds.CheckDeclarations(ds, kind, "") {
			if !seen[r.Object] {
				names = append(names, r.Object)
				seen[r.Object] = true
			}
			p.Declarations = append(p.Declarations, fmt.Sprintf("controller %s: %s%s: its declaration does not check against the store's kinds: %s", r.Object, r.Code, declFieldAt(r.Field), r.Message))
			if why == "" {
				why = "this release's declarations do not check against the store's kinds"
			}
		}
	}
	if len(names) > 0 {
		p.Refusal = fmt.Errorf("release %d does not bring this store forward from cluster version %d: the stored declarations of %d controllers differ from this release's (%s): %s. A release brings a declaration forward only when the store holds nothing that depends on the one it replaces, and here %s; nothing is written: start the store with the release that made it, or start this release on a new directory",
			p.To, p.From, len(names), CodeDeclarations, strings.Join(names, ", "), why)
		return nil
	}
	p.Decls = steps
	return nil
}

func declFieldAt(f string) string {
	if f == "" {
		return ""
	}
	return " at " + f
}
