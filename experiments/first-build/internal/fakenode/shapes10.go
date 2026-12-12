package fakenode

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

// FileOrders is where the fake node notes each backup and restore order it is sent (protocol
// 14; plans/release-10-shapes.md), one line each, with no secret value. The fake node takes no
// backup and makes no volume from one. Release 10 sends no order, so the file stays absent; a
// script reads its absence as "no order was sent", for a session at any version, since the
// fake node decodes every field this binary knows whatever version its session speaks.
const FileOrders = "orders"

// noteOrders appends a line for each order among vols to DIR/orders.
func (n *Node) noteOrders(vols []nodeproto.Volume) {
	var b strings.Builder
	for _, v := range vols {
		if v.Backup != nil {
			fmt.Fprintf(&b, "backup %s run %s store %s\n", v.Name, v.Backup.Run, v.Backup.Store)
		}
		if v.Restore != nil {
			fmt.Fprintf(&b, "restore %s run %s backup %s\n", v.Name, v.Restore.Run, v.Restore.Backup)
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
