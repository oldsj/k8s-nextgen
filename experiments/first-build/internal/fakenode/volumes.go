package fakenode

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

// The fake node keeps each volume it made as an empty file, DIR/volumes/<id>, as the real node
// keeps a logical volume. Removing the file loses the volume, as lvremove does on a real node:
// stage 2 does that to show that a volume the control plane says exists is never made again.

func (n *Node) volumeFile(id ident.ID) string { return filepath.Join(n.Dir, "volumes", id.String()) }

// VolumeLost is why a volume the node was told exists is missing.
func VolumeLost(name string) string {
	return fmt.Sprintf("volume %s existed on this node and is gone from its volume group; it is not made again, empty", name)
}

// SyncVolumes applies the Assign's volumes: an active volume the node lacks is made, unless
// the control plane says its data exists (Volume.existing), when it is missing. It returns the
// missing ones, with why.
func (n *Node) SyncVolumes(vols []nodeproto.Volume) map[ident.ID]string {
	missing := map[ident.ID]string{}
	n.syncBackups(vols, time.Now()) // backups.go
	n.noteOrders(vols)              // shapes10.go
	for _, v := range vols {
		if v.State != "active" {
			continue
		}
		p := n.volumeFile(v.ID)
		if _, err := os.Stat(p); err == nil {
			continue
		} else if !errors.Is(err, os.ErrNotExist) {
			missing[v.ID] = err.Error()
			continue
		}
		if v.Existing {
			missing[v.ID] = VolumeLost(v.Name)
			continue
		}
		if v.Restore != nil { // made from a backup at the fake target, or not at all (restore.go)
			if why := n.restoreVolume(v, time.Now()); why != "" {
				missing[v.ID] = why
			}
			continue
		}
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err == nil {
			err = os.WriteFile(p, nil, 0o644)
		}
	}
	n.missing = missing
	return missing
}
