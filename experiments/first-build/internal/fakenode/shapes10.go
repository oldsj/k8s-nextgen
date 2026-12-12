package fakenode

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

// FileOrders is where the fake node notes each backup and restore order it is sent (protocol
// 14; plans/release-10-shapes.md), one line each, with no secret value. The fake node takes no
// backup and makes no volume from one: it answers a backup order from its script (backups.go).
// A backup run is noted once, when it is first sent. With no backup target nothing is ordered,
// so the file stays absent; a script reads its absence as "no order was sent", for a session at
// any version, since the fake node decodes every field this binary knows whatever version its
// session speaks.
const FileOrders = "orders"

// noteOrders appends a line for each order among vols to DIR/orders. Each run is noted once,
// when it is first sent. The repository's key is never written: the line gives its identifier as
// keyName makes it, as secrets.BackupKeyID does, from the key sent ("none" for no key, "malformed" for one that is
// not 64 hex digits), and the root key's identifier the order names (key_id).
func (n *Node) noteOrders(vols []nodeproto.Volume) {
	var b strings.Builder
	for _, v := range vols {
		if v.Backup != nil && !n.backups.noted[v.Backup.Run] {
			n.backups.noted[v.Backup.Run] = true
			fmt.Fprintf(&b, "backup %s run %s store %s continues %s repository %s key %s key_id %s\n", v.Name, v.Backup.Run, v.Backup.Store,
				orNone(v.Backup.Continues), v.Backup.Repository.Address, keyName(v.Backup.Repository.Key), orNone(v.Backup.KeyID))
		}
		if v.Restore != nil && !n.backups.noted[v.Restore.Run] {
			n.backups.noted[v.Restore.Run] = true
			// key_id is protocol 15's (plans/release-11.md, Part 2): "none" when absent, as it is
			// until slice B fills it and below version 15.
			keyID := ""
			if v.Restore.KeyID != nil {
				keyID = *v.Restore.KeyID
			}
			fmt.Fprintf(&b, "restore %s run %s backup %s repository %s key %s key_id %s\n", v.Name, v.Restore.Run, v.Restore.Backup,
				v.Restore.Repository.Address, keyName(v.Restore.Repository.Key), orNone(keyID))
		}
	}
	if b.Len() == 0 {
		return
	}
	f, err := os.OpenFile(filepath.Join(n.Dir, FileOrders), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		return
	}
	f.WriteString(b.String())
	f.Close()
}

// keyName is a repository key's identifier, never the key.
func keyName(hexKey string) string {
	if hexKey == "" {
		return "none"
	}
	k, err := hex.DecodeString(hexKey)
	if err != nil || len(k) != 32 {
		return "malformed"
	}
	defer clear(k)
	// The same identifier as secrets.BackupKeyID, written out here: the fake node shares only
	// the schema with the control plane and does not import its packages (scripts/stage2.sh's
	// import rule). scripts/backup-restore.sh L6.0 fails if the two ever differ.
	h := sha256.Sum256(append([]byte("nextgen backup repository key id\x00"), k...))
	return hex.EncodeToString(h[:8])
}

func orNone(s string) string {
	if s == "" {
		return "none"
	}
	return s
}
