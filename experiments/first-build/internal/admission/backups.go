package admission

import (
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strconv"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// What plan says about backups (plans/lose-the-machine.md, L2). Every changeset that touches a
// volume or the backup target says, under each volume, where it is backed up, how often and
// how many are wanted, or that it is not and why; a volume backed up to nothing is a warning,
// W0302. A delete of the target while volumes are backed up to it is refused, R0904. Nothing
// here reads a credential's value or derives a key: the target's credential is a reference to
// a secret, and only its name is ever in the store.
//
// The reads are exported for the API's `view volume` and `status` (internal/api/backups.go).
const (
	// CodeTargetInUse refuses a delete of the target while volumes are backed up to it.
	CodeTargetInUse = "R0904"
	// CodeClassNoBackup is a placeholder, not yet given out: a warning that a volume's class has
	// no way to be backed up yet. Only Pinned volumes are made by a node, and only they will be
	// backed up (by an LVM snapshot, L3).
	CodeClassNoBackup = "W0303"
	// BackupController is the controller that takes backups (L1). Until its declaration is in
	// the store, nothing takes one, and plan and view say so.
	BackupController = "backups"
)

// BackupTarget is the cluster's backup target: the backup_target named default in the root
// tenant. Its address holds no user or password (R0903 refuses one that does).
type BackupTarget struct {
	ID      ident.ID `json:"id"`
	Name    string   `json:"name"`
	Address string   `json:"address"`
}

// VolumeBackupRecord is a volume's volume_backup decision, as controller:backups keeps it (L1).
type VolumeBackupRecord struct {
	Newest      string `json:"newest,omitempty"`    // the newest good backup's identifier at the target
	NewestAt    string `json:"newest_at,omitempty"` // when it was taken, RFC 3339
	NewestBytes int64  `json:"newest_bytes,omitempty"`
	Listed      int64  `json:"listed"` // how many backups of the volume the target listed last
	Run         string `json:"run,omitempty"`
	RunAt       string `json:"run_at,omitempty"`
	Failures    int64  `json:"failures,omitempty"`
	LastError   string `json:"last_error,omitempty"`
	DueMs       int64  `json:"due_ms,omitempty"` // the next run's due time, Unix ms (the wall clock)
	MadeFrom    string `json:"made_from,omitempty"`
	MadeFromAt  string `json:"made_from_at,omitempty"`
	// MadeFromStore is the identity of the store that wrote the backup the volume was made
	// from (L6); none for a backup taken by hand.
	MadeFromStore string `json:"made_from_store,omitempty"`
	// NewestSet is the backup set the newest good backup was taken in (release 13, T1), "" alone.
	NewestSet string `json:"newest_set,omitempty"`
}

// BackupCounts are the live volumes of every tenant: backed up to the target (on, with a
// target), declared off, and on with no target to go to.
type BackupCounts struct {
	ToTarget int `json:"to_target"`
	Off      int `json:"off"`
	NoTarget int `json:"no_target"`
}

// BackupRepository is the address of a volume's restic repository at the target: one for each
// volume, by tenant path and name, as its key is derived (internal/secrets/backupkey.go). The
// name is flat, the tenant's full path with a dot for each "/", a dot and the volume
// (root.home.pg-data): the backup server tried makes no repository deeper than two path
// segments, and a name holds no dot, so the form cannot name two volumes.
func BackupRepository(address, tenantPath, volume string) string {
	return strings.TrimRight(address, "/") + "/" + strings.ReplaceAll(tenantPath, "/", ".") + "." + volume
}

// Every renders a backup period in ms as the shortest whole unit: "24h", "90m", "45s".
func Every(ms int64) string {
	switch {
	case ms > 0 && ms%3600000 == 0:
		return strconv.FormatInt(ms/3600000, 10) + "h"
	case ms > 0 && ms%60000 == 0:
		return strconv.FormatInt(ms/60000, 10) + "m"
	}
	return strconv.FormatFloat(float64(ms)/1000, 'f', -1, 64) + "s"
}

// FindBackupTarget reads the live backup target.
func FindBackupTarget(v store.View) (BackupTarget, bool, error) {
	root, err := v.Tenant(kinds.RootTenant)
	if err != nil {
		return BackupTarget{}, false, err
	}
	kr, err := v.Kind(root.ID, "backup_target")
	if errors.Is(err, store.ErrNotFound) {
		return BackupTarget{}, false, nil
	}
	if err != nil {
		return BackupTarget{}, false, err
	}
	o, err := v.Object(root.ID, kr.Kind, "default")
	if errors.Is(err, store.ErrNotFound) {
		return BackupTarget{}, false, nil
	}
	if err != nil {
		return BackupTarget{}, false, err
	}
	return BackupTarget{ID: o.ID, Name: o.Name, Address: view.FStr(kr, o, kinds.BackupTargetAddress)}, true, nil
}

// BackupsRun says whether controller:backups is declared in the store: until it is, nothing
// takes a backup, whatever a volume says.
func BackupsRun(v store.View) (bool, error) {
	root, err := v.Tenant(kinds.RootTenant)
	if err != nil {
		return false, err
	}
	kr, err := v.Kind(root.ID, "controller")
	if errors.Is(err, store.ErrNotFound) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	_, err = v.Object(root.ID, kr.Kind, BackupController)
	if errors.Is(err, store.ErrNotFound) {
		return false, nil
	}
	return err == nil, err
}

// ReadVolumeBackup reads a volume's volume_backup decision, if controller:backups wrote one.
func ReadVolumeBackup(v store.View, volume ident.ID) (VolumeBackupRecord, bool, error) {
	root, err := v.Tenant(kinds.RootTenant)
	if err != nil {
		return VolumeBackupRecord{}, false, err
	}
	kr, err := v.Kind(root.ID, "volume_backup")
	if errors.Is(err, store.ErrNotFound) {
		return VolumeBackupRecord{}, false, nil
	}
	if err != nil {
		return VolumeBackupRecord{}, false, err
	}
	rows, err := v.ByIndex(kr.Kind, kinds.StrValue(volume.String()))
	if err != nil {
		return VolumeBackupRecord{}, false, err
	}
	for _, o := range rows {
		if o.State != store.Live {
			continue
		}
		return VolumeBackupRecord{
			Newest: view.Str(kr, o, "newest"), NewestAt: view.Str(kr, o, "newest_at"), NewestBytes: view.Int(kr, o, "newest_bytes"),
			Listed: view.Int(kr, o, "listed"), Run: view.Str(kr, o, "run"), RunAt: view.Str(kr, o, "run_at"),
			Failures: view.Int(kr, o, "failures"), LastError: view.Str(kr, o, "last_error"), DueMs: view.Int(kr, o, "due_ms"),
			MadeFrom: view.Str(kr, o, "made_from"), MadeFromAt: view.Str(kr, o, "made_from_at"), MadeFromStore: view.Str(kr, o, "made_from_store"),
			NewestSet: view.Str(kr, o, "newest_set"),
		}, true, nil
	}
	return VolumeBackupRecord{}, false, nil
}

// eachVolume calls f for every live volume of every tenant.
func eachVolume(v store.View, f func(t store.Tenant, kr kinds.KindRev, o store.Object)) error {
	k, err := view.LoadKinds(v)
	if err != nil {
		return err
	}
	ts, err := view.Tenants(v, k)
	if err != nil {
		return err
	}
	for _, t := range ts {
		var after store.Position
		for {
			objs, next, err := v.List(t.ID, k.Volume.Kind, after, 0)
			if err != nil {
				return err
			}
			for _, o := range objs {
				if o.State != store.Live {
					continue
				}
				kr, err := v.KindRev(o.KindRev)
				if err != nil {
					return err
				}
				f(t, kr, o)
			}
			if next.Done() {
				break
			}
			after = next
		}
	}
	return nil
}

// CountBackups counts every tenant's live volumes by what becomes of their data, and reads
// the target.
func CountBackups(v store.View) (BackupCounts, BackupTarget, bool, error) {
	tg, has, err := FindBackupTarget(v)
	if err != nil {
		return BackupCounts{}, tg, has, err
	}
	var c BackupCounts
	err = eachVolume(v, func(_ store.Tenant, kr kinds.KindRev, o store.Object) {
		switch {
		case view.FStr(kr, o, kinds.VolumeBackup) == "off":
			c.Off++
		case has:
			c.ToTarget++
		default:
			c.NoTarget++
		}
	})
	return c, tg, has, err
}

// setLines adds what plan says about backup sets (release 13, T1; plans/release-13.md,
// decisions 1 and 5): under each volume the changeset puts, the volumes it is backed up together
// with and, when another member's period is shorter, the set's period; under each volume it
// writes, the set's other volumes whose period changes with it, faster or slower; under each
// workload the changeset writes, the volumes that are no longer, or are now, backed up together
// because of it. A set is the volumes of tenant t, with backup on, whose workloads are joined by
// declared calls (view.SetGroups), before the changeset and after it.
func setLines(v store.View, t, root store.Tenant, vols, wls []*pending, lines map[string][]string) error {
	type wl struct {
		kr kinds.KindRev
		o  store.Object
	}
	wkr, err := v.Kind(root.ID, "workload")
	if err != nil {
		return err
	}
	vk, err := v.Kind(root.ID, "volume")
	if err != nil {
		return err
	}
	stored, err := store.ListAll(v, t.ID, wkr.Kind)
	if err != nil {
		return err
	}
	storedVols, err := store.ListAll(v, t.ID, vk.Kind)
	if err != nil {
		return err
	}
	krs := map[ident.ID]kinds.KindRev{}
	kindRev := func(o store.Object) (kinds.KindRev, error) {
		if kr, ok := krs[o.KindRev]; ok {
			return kr, nil
		}
		kr, err := v.KindRev(o.KindRev)
		krs[o.KindRev] = kr
		return kr, err
	}
	asSet := func(kr kinds.KindRev, o store.Object) view.SetWorkload {
		w := view.SetWorkload{Name: o.Name}
		view.FJSON(kr, o, kinds.WorkloadCalls, &w.Calls)
		for _, m := range view.FMounts(kr, o) {
			w.Mounts = append(w.Mounts, m.Volume)
		}
		return w
	}
	// Each volume's backup and period, before and after; a volume that is off or gone is in no set.
	type vol struct {
		on    bool
		every int64
	}
	beforeV, afterV := map[string]vol{}, map[string]vol{}
	for _, o := range storedVols {
		if o.State != store.Live {
			continue
		}
		kr, err := kindRev(o)
		if err != nil {
			return err
		}
		x := vol{on: view.FStr(kr, o, kinds.VolumeBackup) != "off", every: view.FInt(kr, o, kinds.VolumeBackupEvery)}
		beforeV[o.Name], afterV[o.Name] = x, x
	}
	for _, pd := range vols {
		if pd.row.Op == entry.Retire {
			delete(afterV, pd.row.Name)
			continue
		}
		afterV[pd.row.Name] = vol{on: view.FStr(pd.kr, pd.object(), kinds.VolumeBackup) != "off", every: view.FInt(pd.kr, pd.object(), kinds.VolumeBackupEvery)}
	}
	var before, after []view.SetWorkload
	pend := map[string]*pending{}
	for _, pd := range wls {
		pend[pd.row.Name] = pd
	}
	for _, o := range stored {
		if o.State == store.Retired {
			continue
		}
		kr, err := kindRev(o)
		if err != nil {
			return err
		}
		before = append(before, asSet(kr, o))
		if _, ok := pend[o.Name]; !ok {
			after = append(after, asSet(kr, o))
		}
	}
	for _, pd := range wls {
		if pd.row.Op != entry.Retire {
			after = append(after, asSet(pd.kr, pd.object()))
		}
	}
	groups := func(ws []view.SetWorkload, vs map[string]vol) ([]view.SetGroup, map[string][]string) {
		var out []view.SetGroup
		of := map[string][]string{}
		for _, g := range view.SetGroups(ws) {
			var on []string
			for _, n := range g.Volumes {
				if x, ok := vs[n]; ok && x.on {
					on = append(on, n)
				}
			}
			g.Volumes = on
			out = append(out, g)
			for _, n := range on {
				of[n] = on
			}
		}
		return out, of
	}
	beforeG, beforeOf := groups(before, beforeV)
	afterG, afterOf := groups(after, afterV)
	and := func(ns []string) string {
		if len(ns) < 2 {
			return strings.Join(ns, "")
		}
		return strings.Join(ns[:len(ns)-1], ", ") + " and " + ns[len(ns)-1]
	}
	others := func(set []string, self string) []string {
		var out []string
		for _, n := range set {
			if n != self {
				out = append(out, n)
			}
		}
		return out
	}
	// A volume's period: in a set of two or more, the shortest among its members (decision 5).
	period := func(n string, vs map[string]vol, of map[string][]string) int64 {
		p := vs[n].every
		for _, m := range of[n] {
			if e := vs[m].every; e > 0 && e < p {
				p = e
			}
		}
		return p
	}
	written := map[string]bool{}
	for _, pd := range vols {
		written[pd.row.Name] = true
	}
	// moved is the line under volume self that names the other volumes of its set, before the
	// changeset or after it, whose period changes with it: the set runs faster when self's period
	// becomes the shortest, slower when it was and is no longer, or when self leaves the set. A
	// volume the changeset also writes is left out: its own lines say its period.
	moved := func(self string) string {
		type move struct{ from, to int64 }
		var order []move
		names := map[move][]string{}
		seen := map[string]bool{self: true}
		for _, n := range append(slices.Clone(beforeOf[self]), afterOf[self]...) {
			b, a := beforeV[n], afterV[n]
			if seen[n] || written[n] || !b.on || !a.on {
				continue
			}
			seen[n] = true
			m := move{period(n, beforeV, beforeOf), period(n, afterV, afterOf)}
			if m.from == m.to {
				continue
			}
			if _, ok := names[m]; !ok {
				order = append(order, m)
			}
			names[m] = append(names[m], n)
		}
		if len(order) == 0 {
			return ""
		}
		var says []string
		for _, m := range order {
			is, was := "is", "it was"
			if len(names[m]) > 1 {
				is, was = "are", "they were"
			}
			says = append(says, fmt.Sprintf("%s %s backed up every %s from now, where %s every %s", and(names[m]), is, Every(m.to), was, Every(m.from)))
		}
		if len(afterOf[self]) < 2 {
			return "the set it leaves runs at the shortest period among its volumes, so the runs of the volumes it was backed up with change: " + strings.Join(says, "; ")
		}
		return "the set runs at the shortest period among its volumes, so the runs of its other volumes change with this one: " + strings.Join(says, "; ")
	}
	// Under each volume put: the set after the changeset, and its period.
	for _, pd := range vols {
		set := afterOf[pd.row.Name]
		if pd.row.Op == entry.Retire || len(set) < 2 {
			continue
		}
		key := "volume/" + pd.row.Name
		lines[key] = append(lines[key], fmt.Sprintf("backed up together with %s, as one set: their workloads are joined by declared calls, and one run on their node backs them up at one instant (a set whose volumes are on two nodes is backed up in parts, one instant each)", and(others(set, pd.row.Name))))
		own, short, by := afterV[pd.row.Name].every, afterV[pd.row.Name].every, ""
		for _, n := range set {
			if e := afterV[n].every; e > 0 && e < short {
				short, by = e, n
			}
		}
		if by != "" {
			lines[key] = append(lines[key], fmt.Sprintf("runs at the set's period, every %s, which is %s's: its own, every %s, is longer, so it is backed up more often than it says", Every(short), by, Every(own)))
		}
	}
	// Under each volume written, retired too: the set's other volumes whose runs change with it.
	for _, pd := range vols {
		if l := moved(pd.row.Name); l != "" {
			lines["volume/"+pd.row.Name] = append(lines["volume/"+pd.row.Name], l)
		}
	}
	// Under each workload written: the sets it splits and the sets it joins.
	touches := func(g view.SetGroup) []string {
		var out []string
		for _, w := range g.Workloads {
			if _, ok := pend[w]; ok {
				out = append(out, w)
			}
		}
		return out
	}
	parts := func(vs []string, of map[string][]string) string {
		var out []string
		seen := map[string]bool{}
		for _, n := range vs {
			if seen[n] {
				continue
			}
			var p []string
			for _, m := range vs {
				if slices.Contains(of[n], m) || m == n {
					p = append(p, m)
					seen[m] = true
				}
			}
			if len(p) == 1 {
				out = append(out, p[0]+" alone")
			} else {
				out = append(out, and(p)+" together")
			}
		}
		return and(out)
	}
	add := func(ws []string, line string) {
		for _, w := range ws {
			lines["workload/"+w] = append(lines["workload/"+w], line)
		}
	}
	for _, g := range beforeG {
		// Split: two of its volumes are no longer in one set. One that grew is not split.
		split := false
		for _, n := range g.Volumes {
			for _, m := range g.Volumes {
				split = split || !slices.Contains(afterOf[n], m) && m != n
			}
		}
		if !split {
			continue
		}
		add(touches(g), fmt.Sprintf("volumes %s are no longer backed up together: no declared call joins all their workloads now, so they are backed up as %s, each part at its own instant", and(g.Volumes), parts(g.Volumes, afterOf)))
	}
	for _, g := range afterG {
		// Joined: two of its volumes were not in one set before.
		joined := false
		for _, n := range g.Volumes {
			for _, m := range g.Volumes {
				joined = joined || !slices.Contains(beforeOf[n], m) && m != n
			}
		}
		if !joined {
			continue
		}
		add(touches(g), fmt.Sprintf("volumes %s are now backed up together, as one set: declared calls join their workloads, and one run on their node backs them up at one instant", and(g.Volumes)))
	}
	return nil
}

// checkBackups finds what plan says about backups for a changeset in tenant t: lines under each
// volume and under the target, keyed "volume/NAME" and "backup_target/NAME", and warnings. It
// refuses a delete of the target while a volume of any tenant is backed up to it (R0904).
func (a *Admitter) checkBackups(v store.View, t store.Tenant, root store.Tenant, objs []*pending, add func(kinds.Rejection)) (map[string][]string, []string, error) {
	var vols, wls []*pending
	var tgt *pending
	for _, pd := range objs {
		if pd.newKR != nil || pd.kr.Tenant != root.ID {
			continue
		}
		switch pd.kr.Name {
		case "volume":
			vols = append(vols, pd)
		case "workload":
			wls = append(wls, pd)
		case "backup_target":
			if pd.row.Tenant == root.ID && pd.row.Name == "default" {
				tgt = pd
			}
		}
	}
	if len(vols) == 0 && len(wls) == 0 && tgt == nil {
		return nil, nil, nil
	}
	if len(vols) == 0 && tgt == nil { // a change of workloads alone: what it does to backup sets
		lines := map[string][]string{}
		return lines, nil, setLines(v, t, root, vols, wls, lines)
	}
	before, had, err := FindBackupTarget(v)
	if err != nil {
		return nil, nil, err
	}
	// The target after the changeset.
	after, has := before, had
	if tgt != nil {
		if tgt.row.Op == entry.Retire {
			after, has = BackupTarget{}, false
		} else {
			after, has = BackupTarget{ID: tgt.row.ID, Name: tgt.row.Name, Address: view.FStr(tgt.kr, tgt.object(), kinds.BackupTargetAddress)}, true
		}
	}
	runs, err := BackupsRun(v)
	if err != nil {
		return nil, nil, err
	}
	idle := ""
	if !runs {
		idle = "nothing takes a backup yet: controller:backups is not running in this release (plans/lose-the-machine.md, L1)"
	}
	lines := map[string][]string{}
	var warns []string

	for _, pd := range vols {
		name, key := pd.row.Name, "volume/"+pd.row.Name
		o := pd.object()
		repo := func(tg BackupTarget) string { return BackupRepository(tg.Address, t.Path, name) }
		if pd.row.Op == entry.Retire {
			if had {
				ls := fmt.Sprintf("its backups stay at the target, in repository %s: deleting the volume removes none of them", repo(before))
				if rec, ok, err := ReadVolumeBackup(v, pd.row.ID); err != nil {
					return nil, nil, err
				} else if ok {
					ls += fmt.Sprintf(", and the target held %d of them when it last listed them", rec.Listed)
				}
				lines[key] = append(lines[key], ls)
			} else {
				lines[key] = append(lines[key], "no backup of it is kept anywhere: no backup target is declared")
			}
			continue
		}
		backup := view.FStr(pd.kr, o, kinds.VolumeBackup)
		every := Every(view.FInt(pd.kr, o, kinds.VolumeBackupEvery))
		keep := view.FInt(pd.kr, o, kinds.VolumeBackupKeep)
		if class := view.FStr(pd.kr, o, kinds.VolumeClass); class != "pinned" {
			warns = append(warns, fmt.Sprintf("warning[%s]: volume %s in %s: class %s has no way to be backed up yet: only a pinned volume is made by a node, and backed up by a snapshot there; its backup fields are kept as declared (backup %s, every %s, keep %d), and nothing backs it up while its class is %s",
				CodeClassNoBackup, name, t.Path, class, backup, every, keep, class))
			continue
		}
		wasOn := false
		if f, ok := pd.kr.FieldByName(kinds.VolumeBackup.Name); ok && pd.row.Op == entry.Update {
			if ov, changed := pd.row.Old[f.ID]; changed && ov.Str != nil && *ov.Str == "on" {
				wasOn = true
			}
		}
		switch {
		case backup == "off" && wasOn && had:
			rec, ok, err := ReadVolumeBackup(v, pd.row.ID)
			if err != nil {
				return nil, nil, err
			}
			n, as := int64(0), "none has been listed yet"
			if ok {
				n, as = rec.Listed, "as last listed"
			}
			lines[key] = append(lines[key], fmt.Sprintf("backup turned off: the target holds %d backups of it in repository %s (%s); they stay there, and no new one is made", n, repo(before), as))
		case backup == "off" && wasOn:
			lines[key] = append(lines[key], "backup turned off: no backup target was declared, so no backup of it was made, and none will be")
		case backup == "off":
			lines[key] = append(lines[key], "not backed up: the volume says backup: off")
		case has:
			lines[key] = append(lines[key], fmt.Sprintf("backed up to %s, in repository %s, every %s; %d good backups wanted, and the cluster removes none", after.Address, repo(after), every, keep))
			if idle != "" {
				lines[key] = append(lines[key], idle)
			}
		default:
			warns = append(warns, fmt.Sprintf("warning[%s]: volume %s in %s: no backup target is declared, so its data will be on one disk only, on the node that makes it, and the store's own backup does not leave the machine either. Two ways on: declare a backup_target named default in the root tenant; or, if this data needs no backup, say backup: off on the volume",
				CodeNoBackupWarn, name, t.Path))
		}
	}

	// A volume made from a backup, and the target's continues (frombackup.go, L6).
	if err := checkFromBackup(v, t, root, objs, vols, tgt, after, has, lines, add); err != nil {
		return nil, nil, err
	}
	if has {
		if err := setLines(v, t, root, vols, wls, lines); err != nil {
			return nil, nil, err
		}
	}
	if tgt == nil {
		return lines, warns, nil
	}
	// The target: what is backed up to it after the changeset, in every tenant. A volume this
	// changeset writes is counted as it is after it.
	pend := map[ident.ID]*pending{}
	for _, pd := range vols {
		pend[pd.row.ID] = pd
	}
	var on []string // tenant path / name
	off := 0
	count := func(path, backup string) {
		if backup == "off" {
			off++
			return
		}
		on = append(on, path)
	}
	err = eachVolume(v, func(vt store.Tenant, kr kinds.KindRev, o store.Object) {
		if pd, ok := pend[o.ID]; ok {
			delete(pend, o.ID)
			if pd.row.Op == entry.Retire {
				return
			}
			count(vt.Path+"/"+o.Name, view.FStr(pd.kr, pd.object(), kinds.VolumeBackup))
			return
		}
		count(vt.Path+"/"+o.Name, view.FStr(kr, o, kinds.VolumeBackup))
	})
	if err != nil {
		return nil, nil, err
	}
	for _, pd := range vols { // new in this changeset
		if _, left := pend[pd.row.ID]; left && pd.row.Op == entry.Insert {
			count(t.Path+"/"+pd.row.Name, view.FStr(pd.kr, pd.object(), kinds.VolumeBackup))
		}
	}
	key := "backup_target/" + tgt.row.Name
	if tgt.row.Op == entry.Retire {
		if len(on) > 0 {
			js, _ := json.Marshal(on)
			refuseDeclared(tgt.kr, tgt.row.Name, "", CodeTargetInUse, map[string]string{"count": strconv.Itoa(len(on)), "volumes": string(js)}, add)
			return lines, warns, nil
		}
		lines[key] = append(lines[key], fmt.Sprintf("no volume is backed up to it (%d say backup: off); the backups already made stay at %s, and none is sent from now", off, before.Address))
		return lines, warns, nil
	}
	if had && before.Address != after.Address {
		lines[key] = append(lines[key], fmt.Sprintf("its address changes: the backups already made stay at %s, and each volume's next backup goes to %s", before.Address, after.Address))
	}
	lines[key] = append(lines[key], fmt.Sprintf("backs up %d volumes, in every tenant; %d say backup: off and are not", len(on), off))
	if idle != "" {
		lines[key] = append(lines[key], idle)
	}
	return lines, warns, nil
}
