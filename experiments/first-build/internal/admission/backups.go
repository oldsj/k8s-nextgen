package admission

import (
	"encoding/json"
	"errors"
	"fmt"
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

// checkBackups finds what plan says about backups for a changeset in tenant t: lines under each
// volume and under the target, keyed "volume/NAME" and "backup_target/NAME", and warnings. It
// refuses a delete of the target while a volume of any tenant is backed up to it (R0904).
func (a *Admitter) checkBackups(v store.View, t store.Tenant, root store.Tenant, objs []*pending, add func(kinds.Rejection)) (map[string][]string, []string, error) {
	var vols []*pending
	var tgt *pending
	for _, pd := range objs {
		if pd.newKR != nil || pd.kr.Tenant != root.ID {
			continue
		}
		switch pd.kr.Name {
		case "volume":
			vols = append(vols, pd)
		case "backup_target":
			if pd.row.Tenant == root.ID && pd.row.Name == "default" {
				tgt = pd
			}
		}
	}
	if len(vols) == 0 && tgt == nil {
		return nil, nil, nil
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
