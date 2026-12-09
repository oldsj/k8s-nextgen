package admission

import (
	"fmt"
	"path"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/diag"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// checkVolumes checks the changeset's volumes and the volumes its workloads attach, against
// the tenant after the changeset (plans/home-trial.md, C1). Each refusal is one of the volume
// kind's declared diagnoses. It returns what plan prints under each workload that attaches a
// pinned volume.
//
// A workload's mounts[].volume is a reference (plans/typed-references.md, slice 2): whether a
// volume exists, and which one, is the reference as rr resolves it, never a second lookup of
// the name. A volume a workload still attaches is not deleted by the one rule, P0301
// (evaluate.go), which reads the stored references.
func (a *Admitter) checkVolumes(v store.View, t store.Tenant, rr *refResolver, objs []*pending, add func(kinds.Rejection)) (map[string][]string, error) {
	var vols, wls []*pending
	for _, pd := range objs {
		if pd.newKR != nil {
			continue
		}
		switch pd.kr.Name {
		case "volume":
			vols = append(vols, pd)
		case "workload":
			wls = append(wls, pd)
		}
	}
	if len(vols) == 0 && len(wls) == 0 {
		return nil, nil
	}
	k, err := view.LoadKinds(v)
	if err != nil {
		return nil, err
	}
	volKR, err := v.Kind(k.Root, "volume")
	if err != nil {
		return nil, err
	}
	refuse := func(object, field, code string, facts map[string]string, hints ...string) {
		d, _ := volKR.Diagnosis(code)
		r := diag.Render(d, facts)
		msg := withHints(withHints(r.First, r.More), hints)
		add(kinds.Rejection{Code: code, Object: object, Field: field, Message: msg, Help: r.Help, Facts: facts})
	}

	// The volumes the changeset puts, by identity: a reference to one resolves to it.
	putVol := map[ident.ID]*pending{}
	for _, pd := range vols {
		if pd.row.Op == entry.Retire {
			continue
		}
		putVol[pd.row.ID] = pd
		o := pd.object()
		if class := view.FStr(pd.kr, o, kinds.VolumeClass); class != "pinned" {
			refuse(pd.row.Name, "class", "R0301", map[string]string{"volume": pd.row.Name, "class": class, "ability": derive.VolumeAbility(class)})
		}
		if pd.row.Op == entry.Update {
			for _, f := range []kinds.ReadField{kinds.VolumeClass, kinds.VolumeSize} {
				ff, _ := pd.kr.FieldByName(f.Name)
				if _, changed := pd.row.Set[ff.ID]; changed {
					refuse(pd.row.Name, f.Name, "R0305", map[string]string{"volume": pd.row.Name, "field": f.Name})
				}
			}
		}
	}
	// volume is the volume a resolved reference names, as it is after the changeset.
	volume := func(target ident.ID) (store.Object, kinds.KindRev, error) {
		if pd := putVol[target]; pd != nil {
			return pd.object(), pd.kr, nil
		}
		o, err := v.ObjectByID(target)
		if err != nil {
			return store.Object{}, kinds.KindRev{}, err
		}
		kr, err := v.KindRev(o.KindRev)
		return o, kr, err
	}

	// Every workload's mounts after the changeset: the changeset's puts, and the tenant's other
	// workloads that are not retired and that it does not delete.
	attach := map[string]string{} // volume -> the workload that attaches it
	changed := map[string]bool{}
	var put []*pending
	for _, pd := range wls {
		changed[pd.row.Name] = true
		if pd.row.Op != entry.Retire {
			put = append(put, pd)
		}
	}
	var after store.Position
	for {
		ws, nextPos, err := v.List(t.ID, k.Workload.Kind, after, 0)
		if err != nil {
			return nil, err
		}
		for _, w := range ws {
			if w.State == store.Retired || changed[w.Name] {
				continue
			}
			wkr, err := v.KindRev(w.KindRev)
			if err != nil {
				return nil, err
			}
			for _, m := range view.FMounts(wkr, w) {
				attach[m.Volume] = w.Name
			}
		}
		if nextPos.Done() {
			break
		}
		after = nextPos
	}

	lines := map[string][]string{}
	for _, pd := range put {
		name := pd.row.Name
		// user: numbers only. A change of it, on a pinned volume made already, leaves the data
		// with its old owner; plan says so, and nothing migrates it.
		user := view.FStr(pd.kr, pd.object(), kinds.WorkloadUser)
		if _, _, ok := nodeproto.ParseUser(user); user != "" && !ok {
			add(kinds.Rejection{Code: kinds.CodeRange, Object: name, Field: "user",
				Message: fmt.Sprintf("%q is not a user: write UID or UID:GID, as numbers; a name from the image is not resolved", user)})
		}
		oldUser, userChanged := "", false
		if pd.row.Op == entry.Update {
			if old, err := v.ObjectByID(pd.row.ID); err == nil {
				if okr, err := v.KindRev(old.KindRev); err == nil {
					oldUser = view.FStr(okr, old, kinds.WorkloadUser)
					userChanged = oldUser != user
				}
			}
		}
		seen := map[string]bool{}
		first, firstNode := "", "" // the first pinned volume already fixed on a node
		sub := subFieldID(pd.kr, kinds.WorkloadMounts.Name, "volume")
		for i, m := range view.FMounts(pd.kr, pd.object()) {
			field := fmt.Sprintf("mounts[%d]", i)
			if p := path.Clean(m.Path); !strings.HasPrefix(m.Path, "/") || p != m.Path || p == "/" {
				add(kinds.Rejection{Code: kinds.CodeRange, Object: name, Field: field + ".path",
					Message: fmt.Sprintf("%q is not a clean absolute path below /", m.Path)})
			}
			if seen[m.Volume] {
				add(kinds.Rejection{Code: kinds.CodeRange, Object: name, Field: field + ".volume",
					Message: fmt.Sprintf("volume %s is attached twice", m.Volume)})
				continue
			}
			seen[m.Volume] = true
			ref, _, err := rr.at(pd, sub, i)
			if err != nil {
				return nil, err
			}
			if ref.ref.Target.IsZero() {
				hints, err := rr.hints("volume", m.Volume)
				if err != nil {
					return nil, err
				}
				refuse(name, field+".volume", "R0304", map[string]string{"volume": m.Volume, "workload": name, "tenant": t.Path}, hints...)
				continue
			}
			o, vkr, err := volume(ref.ref.Target)
			if err != nil {
				return nil, err
			}
			if other := attach[m.Volume]; other != "" && other != name {
				refuse(name, field+".volume", "R0302", map[string]string{"volume": m.Volume, "workload": name, "other": other})
				continue
			}
			attach[m.Volume] = name
			node := ""
			if !o.ID.IsZero() {
				if node, err = view.VolumeNode(v, k, o.ID); err != nil {
					return nil, err
				}
			}
			if view.FStr(vkr, o, kinds.VolumeClass) == "pinned" && node != "" {
				if first == "" {
					first, firstNode = m.Volume, node
				} else if node != firstNode {
					refuse(name, field+".volume", "R0306", map[string]string{"workload": name, "volume": first, "node": firstNode, "other": m.Volume, "other_node": node})
				}
			}
			if view.FStr(vkr, o, kinds.VolumeClass) == "pinned" {
				lines[name] = append(lines[name], derive.PinnedLine(m.Volume, view.FInt(vkr, o, kinds.VolumeSize), node))
			}
			if view.FStr(vkr, o, kinds.VolumeClass) == "pinned" && node != "" && userChanged {
				lines[name] = append(lines[name], fmt.Sprintf("user %s -> %s: the data already on pinned volume %s keeps its owner (%s); "+
					"it is not changed for you. Change the owner of its files on node %s yourself, or the new user may not read them",
					userText(oldUser), userText(user), m.Volume, userText(oldUser), node))
			}
		}
	}
	return lines, nil
}

// userText is a workload's user as plan prints it.
func userText(u string) string {
	if u == "" {
		return "the image's own user"
	}
	return u
}
