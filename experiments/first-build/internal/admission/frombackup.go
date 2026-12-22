package admission

import (
	"encoding/json"
	"fmt"
	"slices"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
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
//     volume. So is from_backup cleared while the node has not made the volume, that is while
//     its restore has not finished: the node would hold a half-made volume that nothing
//     finishes. A changeset that also raises replacements (volume replace --empty) is not
//     refused: the node makes the volume again, from the backup or empty.
//   - from_backup changed or cleared on a volume fixed on no node yet, that already names a
//     backup by its identifier that no node has made it from, is refused too, R0309 in words of
//     its own: one restore at a time (plans/one-application.md, "Build log: one restore at a
//     time"). "newest" names no backup yet, and may still be changed.
//   - A put that leaves from_backup out of a made volume keeps it: it is spent once the volume is
//     made, and a person's declaration plans as no change after a restore (keepSpentFromBackup).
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
		if from == "" && pd.row.Op != entry.Update {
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
			rec, fixed, err := view.VolumeNodeRecord(v, k, pd.row.ID)
			if err != nil {
				return err
			}
			if fixed {
				made, err := volumeMade(v, k, rec, pd.row.ID)
				if err != nil {
					return err
				}
				if from != "" || !made {
					refuseMade(pd.kr, name, view.Str(k.VolumeNode, rec, "node"), from, was, made, add)
				}
				continue
			}
			// Fixed on no node yet, and already declared to be made from a backup that no node
			// has made it from: refused too (one restore at a time). Two runs of volume restore
			// that declare the volume again at once, from two backups, would otherwise both be
			// admitted, and the backup it came back from would be the later write's. "newest",
			// as apply --recover declares it, names no backup yet, and a person may still name
			// one in its place before a node makes the volume (scripts/backup-restore.sh, L6.5).
			if was != "" && was != "newest" {
				b, ok, err := ReadVolumeBackup(v, pd.row.ID)
				if err != nil {
					return err
				}
				if !ok || b.MadeFrom == "" {
					refuseUnmade(pd.kr, name, from, was, add)
					continue
				}
			}
		}
		if from == "" {
			continue // cleared on a volume no node holds, or with replacements raised: made empty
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
	lines[key] = append(lines[key], fmt.Sprintf("the store's own backup carries on too: nextgen backup push sends to the store's repository when its newest backup is this store's or store %s's", now))
	return nil
}

// volumeMade says whether volume id, fixed on a node by rec, is made there: its node reported it
// made or attached (volume_node's contents existing), or the backups controller recorded the
// backup it was made from (volume_backup's made_from).
func volumeMade(v store.View, k view.Kinds, rec store.Object, id ident.ID) (bool, error) {
	if view.Str(k.VolumeNode, rec, "contents") == "existing" {
		return true, nil
	}
	b, ok, err := ReadVolumeBackup(v, id)
	if err != nil {
		return false, err
	}
	return ok && b.MadeFrom != "", nil
}

// refuseMade refuses from_backup set, changed or cleared on a volume fixed on node, R0309. A made
// volume gets the declared words ("already made"). One not made yet gets words of its own: the
// declared ones would say it is made when it is not, and the seed, which holds them, does not
// move in this release ("Build log: losefix"). Clearing from_backup while the restore has not
// finished is refused too: the node holds a half-made volume that only the restore finishes,
// and it would then hold it with no order to finish it and no volume to start on.
func refuseMade(kr kinds.KindRev, name, node, from, was string, made bool, add func(kinds.Rejection)) {
	facts := map[string]string{"volume": name, "node": node}
	if made {
		refuseDeclared(kr, name, "from_backup", "R0309", facts, add)
		return
	}
	var msg, help string
	switch {
	case was != "":
		which := "backup " + was
		if was == "newest" {
			which = "the newest backup"
		}
		verb := "changed"
		if from == "" {
			verb = "cleared"
		}
		msg = fmt.Sprintf("%s is fixed on node %s and is being made there from %s; the restore has not finished, and from_backup cannot be %s until it has: the node would be left with a half-made volume that nothing finishes", name, node, which, verb)
		help = fmt.Sprintf("leave from_backup as it is and wait: get volume_backup %s --field made_from names the backup once the restore has finished, and view volume %s says what the node is doing; to give the backup up and make the volume empty, run nextgen volume replace %s --empty, which acknowledges the data lost", name, name, name)
	default:
		msg = fmt.Sprintf("%s is fixed on node %s and not made there yet; from_backup is read only when a node first makes a volume, and this node may be making it now", name, node)
		help = fmt.Sprintf("remove from_backup, or run nextgen volume replace %s --empty, which acknowledges the data lost, in the same changeset", name)
	}
	add(kinds.Rejection{Code: "R0309", Object: name, Field: "from_backup", Message: msg, Help: help, Facts: facts})
}

// refuseUnmade refuses from_backup changed or cleared on a volume declared to be made from backup
// was that no node holds yet, R0309, in words of its own: the declared ones say it is made, and
// the seed does not move in this release (plans/one-application.md, "Build log: one restore at a
// time"). The code is R0309's because its rule is the same, from_backup is read once, when a node
// first makes the volume, and is not changed while that is still to come; no other code says so.
func refuseUnmade(kr kinds.KindRev, name, from, was string, add func(kinds.Rejection)) {
	which := "backup " + was
	why := "the volume is made from one backup, and a change now would let the later of two writes choose it, as when two runs of nextgen volume restore of it overlap"
	verb := "changed"
	if from == "" {
		verb, why = "cleared", "the volume would be made empty, and the backup given up"
	}
	add(kinds.Rejection{Code: "R0309", Object: name, Field: "from_backup",
		Message: fmt.Sprintf("%s is declared to be made from %s, and no node has made it yet; from_backup cannot be %s until it has been: %s", name, which, verb, why),
		Help:    fmt.Sprintf("if nextgen volume restore declared it, run that same command again, with the same --from: it finishes that restore; once view volume %s says it is made, another restore may choose another backup; to make it empty instead, delete the volume and declare it again", name),
		Facts:   map[string]string{"volume": name, "node": "none"}})
}

// keepSpentFromBackup: from_backup is how a volume was first filled, and is spent once a node has
// made it. A put of a made volume that leaves from_backup out, and does not raise replacements,
// keeps the stored value, so a person's declaration, which never named the backup that `volume
// restore` or `apply --recover` chose, plans as no change after the restore (plans/one-
// application.md, "Build log: one restore at a time"). Clearing it would change no data either: a
// node reads from_backup only when it first makes a volume. A put that names from_backup, empty or
// not, is read as written, and checkFromBackup judges it. `volume replace --empty` raises
// replacements and leaves from_backup out, so it is cleared, as before, and the volume starts
// empty. vals are the put's values, defaults filled; cur is the stored volume.
func keepSpentFromBackup(v store.View, kr kinds.KindRev, cur store.Object, fields map[string]json.RawMessage, vals map[kinds.FieldID]kinds.Value) error {
	f, ok := kr.FieldByName(kinds.VolumeFromBackup.Name)
	if !ok {
		return nil
	}
	stored := cur.Fields[f.ID]
	if stored.Str == nil || *stored.Str == "" {
		return nil
	}
	if whole, _ := kinds.Defaulted(f, fields); !whole {
		return nil
	}
	if rf, ok := kr.FieldByName(kinds.VolumeReplacements.Name); ok && !kinds.Equal(cur.Fields[rf.ID], vals[rf.ID]) {
		return nil
	}
	k, err := view.LoadKinds(v)
	if err != nil {
		return err
	}
	made := false
	if rec, fixed, err := view.VolumeNodeRecord(v, k, cur.ID); err != nil {
		return err
	} else if fixed {
		if made, err = volumeMade(v, k, rec, cur.ID); err != nil {
			return err
		}
	} else {
		b, ok, err := ReadVolumeBackup(v, cur.ID)
		if err != nil {
			return err
		}
		made = ok && b.MadeFrom != ""
	}
	if made {
		vals[f.ID] = stored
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
