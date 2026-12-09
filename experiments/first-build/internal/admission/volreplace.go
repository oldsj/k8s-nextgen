package admission

import (
	"fmt"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// checkReplace checks a volume put that raises replacements: `volume replace NAME --empty`
// (plans/home-trial.md, C6). It rises by one, only on a pinned volume fixed on a node. Plan
// says the data is gone and which workloads start empty. The API refuses the command first
// while the node still reports the volume present; this check sees only the store.
func checkReplace(v store.View, t store.Tenant, objs []*pending, add func(kinds.Rejection)) (map[string][]string, error) {
	lines := map[string][]string{}
	for _, pd := range objs {
		if pd.kr.Name != "volume" || pd.newKR != nil || pd.row.Op != entry.Update {
			continue
		}
		cur, err := v.ObjectByID(pd.row.ID)
		if err != nil {
			return nil, err
		}
		ckr, err := v.KindRev(cur.KindRev)
		if err != nil {
			return nil, err
		}
		was, now := view.FInt(ckr, cur, kinds.VolumeReplacements), view.FInt(pd.kr, pd.object(), kinds.VolumeReplacements)
		if was == now {
			continue
		}
		bad := func(format string, a ...any) {
			add(kinds.Rejection{Code: kinds.CodeRange, Object: pd.row.Name, Field: "replacements", Message: fmt.Sprintf(format, a...)})
		}
		if now != was+1 {
			bad("replacements rises by one, through volume replace %s --empty; it is %d", pd.row.Name, was)
			continue
		}
		k, err := view.LoadKinds(v)
		if err != nil {
			return nil, err
		}
		rec, fixed, err := view.VolumeNodeRecord(v, k, pd.row.ID)
		if err != nil {
			return nil, err
		}
		if view.FStr(pd.kr, pd.object(), kinds.VolumeClass) != "pinned" || !fixed {
			bad("volume %s is not a pinned volume fixed on a node: there is nothing to replace", pd.row.Name)
			continue
		}
		node := view.Str(k.VolumeNode, rec, "node")
		var users []string
		ws, err := store.ListAll(v, t.ID, k.Workload.Kind)
		if err != nil {
			return nil, err
		}
		for _, w := range ws {
			if w.State != store.Live {
				continue
			}
			wkr, err := v.KindRev(w.KindRev)
			if err != nil {
				return nil, err
			}
			for _, m := range view.FMounts(wkr, w) {
				if m.Volume == pd.row.Name {
					users = append(users, w.Name)
				}
			}
		}
		start := "no workload attaches it now; the next one that does starts empty"
		if len(users) > 0 {
			start = "starts empty for " + strings.Join(users, ", ") + ", on the node its next placement chooses"
		}
		lines[pd.row.Name] = []string{
			fmt.Sprintf("the data of volume %s on node %s is gone: nothing copies or restores it; restore from a dump after the workload starts", pd.row.Name, node),
			start,
			fmt.Sprintf("node %s is no longer sent the volume; if it returns, the data it still holds is not attached to anything", node),
		}
	}
	return lines, nil
}
