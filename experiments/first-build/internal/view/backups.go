package view

import (
	"errors"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// Backups (plans/lose-the-machine.md, L1): the backup target, a volume's volume_backup record,
// and the backup orders a node is sent.

// TargetName is the one backup target's name, in the root tenant (R0902).
const TargetName = "default"

// The backup target's fields this release reads. The kind is the release's as a whole
// (kinds.ReleaseReads), so a person's change to any of them is refused.
var (
	targetAddress    = kinds.ReadField{Kind: "backup_target", Name: "address"}
	targetCredential = kinds.ReadField{Kind: "backup_target", Name: "credential"}
	targetCA         = kinds.ReadField{Kind: "backup_target", Name: "ca"}
	targetContinues  = kinds.ReadField{Kind: "backup_target", Name: "continues"}
)

// BackupTarget is the live backup target.
type BackupTarget struct {
	Object     store.Object
	Address    string // https://HOST[:PORT]/PATH
	Credential string // a secret in the root tenant, with username and password
	CA         string
	Continues  string
}

// ReadBackupTarget reads the live backup target, if there is one. kind is the backup_target
// kind's identity in the root tenant.
func ReadBackupTarget(v store.View, k Kinds, kind ident.ID) (BackupTarget, bool, error) {
	if kind.IsZero() {
		return BackupTarget{}, false, nil
	}
	o, err := v.Object(k.Root, kind, TargetName)
	if errors.Is(err, store.ErrNotFound) {
		return BackupTarget{}, false, nil
	}
	if err != nil {
		return BackupTarget{}, false, err
	}
	if o.State != store.Live {
		return BackupTarget{}, false, nil
	}
	kr, err := v.KindRev(o.KindRev)
	if err != nil {
		return BackupTarget{}, false, err
	}
	return TargetOf(kr, o), true, nil
}

// TargetOf reads a backup target's fields.
func TargetOf(kr kinds.KindRev, o store.Object) BackupTarget {
	return BackupTarget{Object: o, Address: FStr(kr, o, targetAddress), Credential: FStr(kr, o, targetCredential),
		CA: FStr(kr, o, targetCA), Continues: FStr(kr, o, targetContinues)}
}

// VolumeBackupRecord is a volume's live volume_backup decision, if it has one. kind is the
// volume_backup kind's identity.
func VolumeBackupRecord(v store.View, kind, volume ident.ID) (store.Object, bool, error) {
	if kind.IsZero() {
		return store.Object{}, false, nil
	}
	recs, err := v.ByIndex(kind, kinds.StrValue(volume.String()))
	if err != nil {
		return store.Object{}, false, err
	}
	for _, r := range recs {
		if r.State == store.Live {
			return r, true, nil
		}
	}
	return store.Object{}, false, nil
}

// BackupRepository is a volume's repository at the target, one path segment below the
// address: the tenant's full path with each "/" made ".", a ".", and the volume's name, as in
// https://host:8000/cluster/root.home.pg-data. A REST server makes no repository deeper than
// two segments, and a name is [a-z0-9-], so the form is flat and unambiguous. The node takes
// the address as given. It is admission.BackupRepository (internal/admission/backups.go, L2's
// file), written again here until the two are joined.
func BackupRepository(address, tenantPath, volume string) string {
	return strings.TrimRight(address, "/") + "/" + strings.ReplaceAll(tenantPath, "/", ".") + "." + volume
}

// BackupOrderRef is one backup or restore order for a node, without the credential's values or
// the volume's key, which the caller reads outside the view.
type BackupOrderRef struct {
	Volume int // the index in the node's volumes
	Run    ident.ID
	// Restore is the backup a restore order names, the volume's from_backup: a backup's
	// identifier or "newest". "" is a backup order.
	Restore    string
	TenantPath string
	Name       string // the volume's name in its tenant
	Target     BackupTarget
	CredVer    int64 // the credential secret's current version, 0 when it has none
	// Set is a backup set's identifier, its lead's run, on each order of the set's run on the
	// node (release 13, T1); nil for a volume backed up alone. Member marks the order of a
	// member that is not the lead: it carries the lead's run, and the session sends it only
	// from protocol 17 (nodeproto.SetSince).
	Set    *string
	Member bool
}

// BackupOrders lists the backup and restore orders among a node's volumes, while the target is
// there. A backup order is each active volume whose volume_backup record names a run. A run
// ordered and not yet ended stays in the node's set until controller:backups ends it, so the
// node reports it until then; the node runs each run once.
//
// A restore order (plans/lose-the-machine.md, L6) is each active volume that names a backup in
// from_backup, while its node has not made it (Volume.existing is false) or controller:backups
// has not yet recorded which backup it was made from. Its run is the volume's identity, as the
// node's half takes it (internal/agent/agent/restore.go). A node makes a volume from the order
// only when it first makes it, so the order kept until the record is written is not run twice:
// it keeps the node's report of the restore in place until the controller has read it.
func BackupOrders(v store.View, k Kinds, vols []nodeproto.Volume) ([]BackupOrderRef, error) {
	var out []BackupOrderRef
	if len(vols) == 0 {
		return out, nil
	}
	// A store without either kind has no target, so no order.
	tk, err := v.Kind(k.Root, "backup_target")
	if errors.Is(err, store.ErrNotFound) {
		return nil, nil
	} else if err != nil {
		return nil, err
	}
	t, ok, err := ReadBackupTarget(v, k, tk.Kind)
	if err != nil || !ok {
		return nil, err
	}
	rk, err := v.Kind(k.Root, "volume_backup")
	if errors.Is(err, store.ErrNotFound) {
		return nil, nil
	} else if err != nil {
		return nil, err
	}
	var credVer int64
	if c, err := v.Object(k.Root, k.Secret.Kind, t.Credential); err == nil && c.State == store.Live {
		ckr, err := v.KindRev(c.KindRev)
		if err != nil {
			return nil, err
		}
		credVer, _ = SecretVersions(ckr, c)
	} else if err != nil && !errors.Is(err, store.ErrNotFound) {
		return nil, err
	}
	for i, vol := range vols {
		if vol.State != "active" {
			continue
		}
		rec, ok, err := VolumeBackupRecord(v, rk.Kind, vol.ID)
		if err != nil {
			return nil, err
		}
		run, madeFrom := ident.ID{}, ""
		if ok {
			run, _ = ident.Parse(Str(rk, rec, "run"))
			madeFrom = Str(rk, rec, "made_from")
		}
		o, err := v.ObjectByID(vol.ID)
		if err != nil {
			return nil, err
		}
		okr, err := v.KindRev(o.KindRev)
		if err != nil {
			return nil, err
		}
		from := FStr(okr, o, kinds.VolumeFromBackup)
		restore := from != "" && (!vol.Existing || madeFrom == "")
		if run.IsZero() && !restore {
			continue
		}
		tn, err := v.TenantByID(o.Tenant)
		if err != nil {
			return nil, err
		}
		if restore {
			out = append(out, BackupOrderRef{Volume: i, Run: vol.ID, Restore: from, TenantPath: tn.Path, Name: o.Name, Target: t, CredVer: credVer})
		}
		if !run.IsZero() {
			out = append(out, BackupOrderRef{Volume: i, Run: run, TenantPath: tn.Path, Name: o.Name, Target: t, CredVer: credVer})
		}
	}
	return setOrders(v, k, rk, t, vols, out)
}

// setOrders gives each backup set's run on the node its members' orders (release 13, T1;
// plans/release-13.md, decision 6). A run is a set's when its volume leads the set's part on
// the node (FindSetPart) and the part's run backs up more than the lead: each order of it, the
// lead's and one for each other member, carries the lead's run and names the set by it. A
// member with a run of its own is sent that run, not the set's.
func setOrders(v store.View, k Kinds, rk kinds.KindRev, t BackupTarget, vols []nodeproto.Volume, refs []BackupOrderRef) ([]BackupOrderRef, error) {
	at := map[ident.ID]int{}
	for i, vol := range vols {
		if vol.State == "active" {
			at[vol.ID] = i
		}
	}
	out := refs
	for i, ref := range refs {
		if ref.Restore != "" {
			continue
		}
		o, err := v.ObjectByID(vols[ref.Volume].ID)
		if err != nil {
			return nil, err
		}
		set, err := FindBackupSet(v, k, o)
		if err != nil {
			return nil, err
		}
		if !set.Joined() {
			continue
		}
		vn, ok, err := VolumeNodeRecord(v, k, o.ID)
		if err != nil {
			return nil, err
		} else if !ok {
			continue
		}
		part, err := FindSetPart(v, k, rk, set, Str(k.VolumeNode, vn, "node"), k.Root.String(), t)
		if err != nil {
			return nil, err
		}
		if part.Lead.Volume.ID != o.ID || part.Run != ref.Run || !part.Joined() {
			continue
		}
		id := ref.Run.String()
		setID := &id
		out[i].Set = setID
		for _, m := range part.Members {
			j, ok := at[m.Volume.ID]
			if !ok || m.Volume.ID == o.ID {
				continue
			}
			out = append(out, BackupOrderRef{Volume: j, Run: ref.Run, TenantPath: ref.TenantPath, Name: m.Volume.Name, Target: t, CredVer: ref.CredVer,
				Set: setID, Member: true})
		}
	}
	return out, nil
}
