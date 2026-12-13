package admission

import (
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// Release 12's shapes (plans/release-12.md, slice S0). Release 12's seed lands whole, ahead of
// the slices that build it: a workload's cut_off, what a node's session records for the path
// between nodes, R0118 and R0117's reworded help. Plan refuses what is declared and not built,
// by name, so nothing half-built is applied; the slice that builds it changes its refusal here.
// Slice R built replace-now on a workload with no mount; what is left refused is a mount.
const (
	// CodeReplacePinned refuses cut_off replace-now on a workload with any mount, for good: its
	// volume is fixed on its node, so it stays whatever it says (plans/release-12.md,
	// decision 2).
	CodeReplacePinned = "P0108"
)

// checkShapes12 refuses cut_off replace-now on a workload with a mount (P0108). root is the
// root tenant.
func checkShapes12(root store.Tenant, objs []*pending, add func(kinds.Rejection)) {
	for _, pd := range objs {
		if pd.newKR != nil || pd.kr.Tenant != root.ID || pd.kr.Name != "workload" || pd.row.Op == entry.Retire {
			continue // a kind of a tenant's own, not the seed's, or a delete
		}
		o := pd.object()
		if view.FStr(pd.kr, o, kinds.WorkloadCutOff) != "replace-now" {
			continue
		}
		name := pd.row.Name
		if ms := view.FMounts(pd.kr, o); len(ms) > 0 {
			add(kinds.Rejection{Code: CodeReplacePinned, Object: name, Field: "cut_off",
				Message: fmt.Sprintf("workload %s mounts volume %s, which is fixed on its node, so it cannot be placed elsewhere while that node is silent: remove cut_off, or keep it at stay", name, ms[0].Volume)})
		}
		// Slice R built replace-now on a workload that mounts nothing: it is not refused.
	}
}
