package admission

import (
	"fmt"
	"slices"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// What plan says and refuses about a volume made from a backup and about `nextgen backup
// continue` (plans/lose-the-machine.md, L6).
//
//   - A volume whose from_backup is set, new or changed, is made from that backup (or the
//     newest) when a node first makes it. Plan says so, that writes after the backup are not in
//     it, and which workloads start on it and which are held.
//   - from_backup set, or changed, on a volume already fixed on a node is refused, R0309 [made]:
//     the node may have made it already, and a node reads the order only when it first makes a
//     volume. A changeset that also raises replacements (volume replace --empty) is not refused:
//     the node makes the volume again, from the backup.
//   - from_backup with no backup target after the changeset is refused: no node could restore
//     it, and it would be made empty in its place. Release 10 gave this case no code; R0904,
//     the target's code for the volumes that need it, is used with these words.
//   - The target's continues, changed: plan names every volume it lets write, as far as this
//     store knows: those made from that store's backup, and those whose node found that store's
//     backup newest at their repository (R0308 open on them, naming it).

// targetContinues is the backup target's continues field.
var targetContinues = kinds.ReadField{Kind: "backup_target", Name: "continues"}

// checkFromBackup adds plan's lines for from_backup and continues to lines, and refuses as
// above. vols are the changeset's volumes, tgt the target it writes or nil; has says whether a
// target is there after the changeset.
func checkFromBackup(v store.View, t, root store.Tenant, objs, vols []*pending, tgt *pending, after BackupTarget, has bool, lines map[string][]string, add func(kinds.Rejection)) error {
	var k view.Kinds
	loaded := false
	kindsOnce := func() error {
		if loaded {
			return nil
		}
		var err error
		k, err = view.LoadKinds(v)
		loaded = err == nil
		return err
	}
	for _, pd := range vols {
		if pd.row.Op == entry.Retire {
			continue
		}
		name, key := pd.row.Name, "volume/"+pd.row.Name
		o := pd.object()
		from := view.FStr(pd.kr, o, kinds.VolumeFromBackup)
		if from == "" {
			continue
		}
		was, wasR := "", int64(0)
		if pd.row.Op == entry.Update {
			cur, err := v.ObjectByID(pd.row.ID)
			if err != nil {
				return err
			}
			ckr, err := v.KindRev(cur.KindRev)
			if err != nil {
				return err
			}
			was, wasR = view.FStr(ckr, cur, kinds.VolumeFromBackup), view.FInt(ckr, cur, kinds.VolumeReplacements)
		}
		if from == was {
			continue // already set: read only when a node first makes the volume
		}
		if pd.row.Op == entry.Update && view.FInt(pd.kr, o, kinds.VolumeReplacements) == wasR {
			if err := kindsOnce(); err != nil {
				return err
			}
			if rec, fixed, err := view.VolumeNodeRecord(v, k, pd.row.ID); err != nil {
				return err
			} else if fixed {
				refuseDeclared(pd.kr, name, "from_backup", "R0309", map[string]string{"volume": name, "node": view.Str(k.VolumeNode, rec, "node")}, add)
				continue
			}
		}
		if !has {
			add(kinds.Rejection{Code: CodeTargetInUse, Object: name, Field: "from_backup",
				Message: fmt.Sprintf("from_backup %q needs the backup target to make the volume from, and no backup_target named default is declared after this changeset: no node could restore it, and it is not made empty in its place", from),
				Help:    "declare the target in the same changeset, or leave from_backup empty"})
			continue
		}
		which := "backup " + from
		if from == "newest" {
			which = "the newest backup the target lists then"
		}
		lines[key] = append(lines[key],
			fmt.Sprintf("made from %s, in repository %s, when a node first makes it; until the node has made it whole, no instance that attaches it starts", which, BackupRepository(after.Address, t.Path, name)),
			"writes after that backup are not in it: what the volume held after the backup was taken is not restored")
		users, held, err := mountersAfter(v, t, objs, name)
		if err != nil {
			return err
		}
		switch {
		case len(users) == 0 && len(held) == 0:
			lines[key] = append(lines[key], "no workload attaches it now; the first one that does starts on it")
		default:
			if len(users) > 0 {
				lines[key] = append(lines[key], "starts on it: "+strings.Join(users, ", "))
			}
			if len(held) > 0 {
				lines[key] = append(lines[key], "held, and started on it only when the hold is lifted: "+strings.Join(held, ", "))
			}
		}
	}

	if tgt == nil || tgt.row.Op == entry.Retire {
		return nil
	}
	now := view.FStr(tgt.kr, tgt.object(), targetContinues)
	before := ""
	if tgt.row.Op == entry.Update {
		cur, err := v.ObjectByID(tgt.row.ID)
		if err != nil {
			return err
		}
		ckr, err := v.KindRev(cur.KindRev)
		if err != nil {
			return err
		}
		before = view.FStr(ckr, cur, targetContinues)
	}
	if now == before {
		return nil
	}
	key := "backup_target/" + tgt.row.Name
	if now == "" {
		lines[key] = append(lines[key], fmt.Sprintf("carries on from no earlier store: a volume whose newest backup at the target is store %s's is not written again by this store", before))
		return nil
	}
	if now == root.ID.String() {
		lines[key] = append(lines[key], fmt.Sprintf("continues names this store's own identity, %s: it lets no volume write that could not already", now))
		return nil
	}
	if err := kindsOnce(); err != nil {
		return err
	}
	var let []string
	err := eachVolume(v, func(vt store.Tenant, kr kinds.KindRev, vo store.Object) {
		if view.FStr(kr, vo, kinds.VolumeBackup) == "off" {
			return
		}
		why := ""
		if d, open, _ := view.OpenDiagnosisOf(v, k, vo.ID, "R0308"); open && view.Facts(k, d)["store"] == now {
			why = "its node found its backup newest, taken " + view.Facts(k, d)["newest"]
		}
		if rec, ok, _ := ReadVolumeBackup(v, vo.ID); ok && rec.MadeFromStore == now && rec.Newest == "" {
			why = "made from its backup taken " + rec.MadeFromAt
		}
		if why != "" {
			let = append(let, fmt.Sprintf("%s/%s (%s)", vt.Path, vo.Name, why))
		}
	})
	if err != nil {
		return err
	}
	lines[key] = append(lines[key], fmt.Sprintf("carries on from store %s: this store writes over that store's backups at the target, and that store must not write there again; at each run the node still checks that the newest backup is this store's or that store's", now))
	if len(let) == 0 {
		lines[key] = append(lines[key], fmt.Sprintf("it lets no volume write now: no volume was made from store %s's backup, and no node has found that store's backup newest", now))
	} else {
		slices.Sort(let)
		lines[key] = append(lines[key], fmt.Sprintf("it lets %d volumes write: %s", len(let), strings.Join(let, "; ")))
	}
	return nil
}

// mountersAfter is the workloads of tenant t that attach volume name after the changeset: those
// that would start on it, and those held.
func mountersAfter(v store.View, t store.Tenant, objs []*pending, name string) (users, held []string, err error) {
	seen := map[string]bool{}
	note := func(wname string, kr kinds.KindRev, o store.Object) {
		for _, m := range view.FMounts(kr, o) {
			if m.Volume != name {
				continue
			}
			if view.FStr(kr, o, kinds.WorkloadHold) != "" && view.FStr(kr, o, kinds.WorkloadHold) != "none" {
				held = append(held, wname)
			} else {
				users = append(users, wname)
			}
			return
		}
	}
	for _, pd := range objs {
		if pd.newKR != nil || pd.kr.Name != "workload" || pd.row.Tenant != t.ID {
			continue
		}
		seen[pd.row.Name] = true
		if pd.row.Op != entry.Retire {
			note(pd.row.Name, pd.kr, pd.object())
		}
	}
	k, err := view.LoadKinds(v)
	if err != nil {
		return nil, nil, err
	}
	ws, err := store.ListAll(v, t.ID, k.Workload.Kind)
	if err != nil {
		return nil, nil, err
	}
	for _, w := range ws {
		if w.State != store.Live || seen[w.Name] {
			continue
		}
		wkr, err := v.KindRev(w.KindRev)
		if err != nil {
			return nil, nil, err
		}
		note(w.Name, wkr, w)
	}
	slices.Sort(users)
	slices.Sort(held)
	return users, held, nil
}
