package session

import (
	"encoding/hex"
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// Backup and restore orders (plans/lose-the-machine.md, L1 and L6). controller:backups writes a
// run into a volume's volume_backup record; while the record names it, the node that holds the
// volume is sent the order with the volume in each Assign, and reports the run until the order
// is gone. A session below protocol version 14 is sent none (nodeproto.BackupSince): its run is
// never answered, and controller:backups counts it failed after one period, as for a silent node.
//
// A restore order goes with a volume that names a backup in from_backup until its node has made
// it and the controller has recorded which backup it was made from (view.BackupOrders); its run
// is the volume's identity. A session below 14 is sent none either, and its agent would make the
// volume empty: withholding the volume and its instances from such a session is a line in
// serve.go, which L6 did not hold (plans/lose-the-machine.md, "Build log: L6").
//
// The order carries the credential's values and the volume's key. Like a secret's values, they
// go to the node that holds the volume only, and are kept here only as the set's digest.
// An order whose credential cannot be read is withheld, said once in the log, and its run fails
// the same way: the order has no field to carry the reason to the node.

// backupOrders fills the backup or restore order of each volume refs names, in vols, for a
// session at protocol version protocol.
func (r *Registry) backupOrders(n *node, refs []view.BackupOrderRef, vols []nodeproto.Volume, protocol int) {
	said := map[ident.ID]bool{}
	for _, ref := range refs {
		if why := r.backupOrder(ref, &vols[ref.Volume], protocol); why != "" {
			said[ref.Run] = true
			r.mu.Lock()
			old := n.backupSaid[ref.Run]
			r.mu.Unlock()
			if !old {
				order := "backup"
				if ref.Restore != "" {
					order = "restore"
				}
				r.o.Logf("node %s: %s run %s of volume %s not sent: %s", n.name, order, ref.Run, vols[ref.Volume].Name, why)
			}
		}
	}
	r.mu.Lock()
	n.backupSaid = said
	r.mu.Unlock()
}

// backupOrder makes one order, or says why it cannot. A restore order names the root key's
// identifier from protocol version 15 (plans/release-11.md, Part 2), so a restore that fails can
// say whether the cluster's key changed or another cluster wrote the backup; one to a session
// below 15 is release 10's, byte for byte.
func (r *Registry) backupOrder(ref view.BackupOrderRef, vol *nodeproto.Volume, protocol int) string {
	if ref.Member && protocol < nodeproto.SetSince { // a set member's order, under the lead's run, from 17 only
		return ""
	}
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
	repo := nodeproto.Repository{Address: view.BackupRepository(ref.Target.Address, ref.TenantPath, ref.Name),
		Username: string(user), Password: string(pass), CAPEM: ref.Target.CA}
	keyID := ""
	if r.o.BackupKey != nil {
		key, id, err := r.o.BackupKey(ref.TenantPath, ref.Name)
		if err != nil {
			return fmt.Sprintf("volume %s's repository key: %v", ref.Name, err)
		}
		repo.Key, keyID = hex.EncodeToString(key), id
		clear(key)
	} else if ref.Restore != "" {
		// With no key the node could not open the repository, and would fail the restore with
		// a line about the key; it is withheld here with the true one.
		return "this control plane derives no repository key"
	}
	if ref.Restore != "" {
		vol.Restore = &nodeproto.RestoreOrder{Run: ref.Run, Repository: repo, Backup: ref.Restore}
		if protocol >= nodeproto.FileDigestSince && keyID != "" {
			vol.Restore.KeyID = &keyID
		}
		return ""
	}
	vol.Backup = &nodeproto.BackupOrder{Run: ref.Run, Store: r.k.Root.String(), Continues: ref.Target.Continues, Repository: repo, KeyID: keyID}
	if protocol >= nodeproto.SetSince { // a backup set (release 13, T1): below 17, release 12's order
		vol.Backup.Set = ref.Set
	}
	return ""
}
