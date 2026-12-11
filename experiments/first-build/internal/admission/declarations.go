package admission

import (
	"bytes"
	"fmt"
	"sort"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// CodeDeclarations refuses a store whose controller declarations are not this release's
// (plans/controllers.md, slice 5, fix round).
const CodeDeclarations = "P0522"

// declarationsRefusal compares the stored controller declarations with this release's and
// refuses the store when one differs. A declaration is written at the bootstrap and only
// there: no finalize entry rewrites one, and a person may not change one (P0803). So a store
// whose declarations differ was made by another release or another build, and this release's
// controllers would run on declarations they were not built for, or would not start. The
// refusal is set before the finalize entry is built, so nothing is written: the store stays
// at its cluster version and the release that made it still opens it.
//
// It is asked last, after every other refusal, so that an older store is still refused for
// the reason it was refused for before.
func (p *ReleasePlan) declarationsRefusal(v store.View) error {
	stored, err := Declarations(v)
	if err != nil {
		return err
	}
	have := map[string]kinds.Declaration{}
	for _, s := range stored {
		have[s.Name] = s.Declaration
	}
	var names []string
	for _, d := range kinds.SeedDeclarations() {
		s, ok := have[d.Name]
		if !ok {
			names = append(names, d.Name)
			p.Declarations = append(p.Declarations, fmt.Sprintf("controller %s: the store holds no declaration for it", d.Name))
			continue
		}
		want, got := d.Fields(), s.Fields()
		var differ []string
		for f := range want {
			if !bytes.Equal(want[f], got[f]) {
				differ = append(differ, f)
			}
		}
		if len(differ) == 0 {
			continue
		}
		sort.Strings(differ)
		names = append(names, d.Name)
		p.Declarations = append(p.Declarations, fmt.Sprintf("controller %s: its stored declaration differs from this release's in %s", d.Name, strings.Join(differ, ", ")))
	}
	switch {
	case len(names) == 0:
	case p.From == p.To:
		p.Refusal = fmt.Errorf("this store was made by another build of release %d: the stored declarations of %d controllers differ from this build's (%s): %s; start it with the build that made it, or start this build on a new directory",
			p.To, len(names), CodeDeclarations, strings.Join(names, ", "))
	default:
		p.Refusal = fmt.Errorf("release %d does not bring this store forward from cluster version %d: the stored declarations of %d controllers differ from this release's (%s): %s. A release does not bring a declaration forward, and nothing is written; start the store with the release that made it, or start this release on a new directory",
			p.To, p.From, len(names), CodeDeclarations, strings.Join(names, ", "))
	}
	return nil
}
