package session

import (
	"encoding/hex"
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// Backup orders (plans/lose-the-machine.md, L1). controller:backups writes a run into a volume's
// volume_backup record; while the record names it, the node that holds the volume is sent the
// order with the volume in each Assign, and reports the run until the order is gone. A session
// below protocol version 14 is sent none (nodeproto.BackupSince): its run is never answered,
// and controller:backups counts it failed after one period, as for a silent node.
//
// The order carries the credential's values and the volume's key. Like a secret's values, they
// go to the node that holds the volume only, and are kept here only as the set's digest.
// An order whose credential cannot be read is withheld, said once in the log, and its run fails
// the same way: the order has no field to carry the reason to the node.

// backupOrders fills the backup order of each volume refs names, in vols.
func (r *Registry) backupOrders(n *node, refs []view.BackupOrderRef, vols []nodeproto.Volume) {
	said := map[ident.ID]bool{}
	for _, ref := range refs {
		if why := r.backupOrder(ref, &vols[ref.Volume]); why != "" {
			said[ref.Run] = true
			r.mu.Lock()
			old := n.backupSaid[ref.Run]
			r.mu.Unlock()
			if !old {
				r.o.Logf("node %s: backup run %s of volume %s not sent: %s", n.name, ref.Run, vols[ref.Volume].Name, why)
			}
		}
	}
	r.mu.Lock()
	n.backupSaid = said
	r.mu.Unlock()
}

// backupOrder makes one order, or says why it cannot.
func (r *Registry) backupOrder(ref view.BackupOrderRef, vol *nodeproto.Volume) string {
	cred := ref.Target.Credential
	if r.o.Keys == nil {
		return "this control plane holds no secrets, so it cannot read the backup target's credential"
	}
	if ref.CredVer == 0 {
		return fmt.Sprintf("the backup target's credential, secret %s in the root tenant, has no version", cred)
	}
	fields, err := r.o.Keys.ReadFields(r.ctx, kinds.RootTenant, cred, ref.CredVer)
	if err != nil {
		return fmt.Sprintf("the backup target's credential, secret %s version %d: %v", cred, ref.CredVer, err)
	}
	defer func() {
		for _, f := range fields {
			clear(f)
		}
	}()
	user, pass := fields["username"], fields["password"]
	if len(user) == 0 || len(pass) == 0 {
		return fmt.Sprintf("the backup target's credential, secret %s version %d, needs the fields username and password", cred, ref.CredVer)
	}
	o := nodeproto.BackupOrder{Run: ref.Run, Store: r.k.Root.String(), Continues: ref.Target.Continues,
		Repository: nodeproto.Repository{Address: view.BackupRepository(ref.Target.Address, ref.TenantPath, ref.Name),
			Username: string(user), Password: string(pass), CAPEM: ref.Target.CA}}
	if r.o.BackupKey != nil {
		key, id, err := r.o.BackupKey(ref.TenantPath, ref.Name)
		if err != nil {
			return fmt.Sprintf("volume %s's repository key: %v", ref.Name, err)
		}
		o.Repository.Key, o.KeyID = hex.EncodeToString(key), id
		clear(key)
	}
	vol.Backup = &o
	return ""
}
