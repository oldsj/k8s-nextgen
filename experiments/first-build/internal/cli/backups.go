package cli

import (
	"flag"
	"fmt"
	"io"
	"slices"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/api"
	"github.com/oldsj/k8s-nextgen/internal/diag"
)

// viewVolume is `view volume NAME --tenant T` (plans/lose-the-machine.md, L2): where a volume's
// data is, and its backups: where they go, how often, the newest good one and the next due
// time, or why there are none.
func viewVolume(args []string) int {
	fs := flag.NewFlagSet("view volume", flag.ContinueOnError)
	tenant := fs.String("tenant", "", "the tenant's path, root/... (a bare name is under root)")
	cf := connFlags(fs)
	pos, err := Parse(fs, args)
	if err != nil || len(pos) != 1 || *tenant == "" {
		return usageErr("view", "usage: view volume NAME --tenant T")
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	vv, err := c.ViewVolume(cx, TenantPath(*tenant), pos[0])
	if err != nil {
		return fail(err)
	}
	PrintVolume(Out, vv)
	return ExitOK
}

// PrintVolume prints a volume's view.
func PrintVolume(w io.Writer, vv api.VolumeView) {
	fmt.Fprintf(w, "volume %s %s rev %s in %s\n", vv.Name, vv.ID, vv.Rev, vv.Tenant)
	where := "not made on any node yet"
	if vv.Node != "" {
		where = "on node " + vv.Node
	}
	fmt.Fprintf(w, "  class     %s, %s, %s\n", vv.Class, diag.Bytes(vv.Size), where)
	every := admission.Every(vv.Every)
	idle := !vv.Runs && vv.Backup == "on" && vv.Target != nil
	switch {
	case vv.Backup == "off":
		fmt.Fprintf(w, "  backup    off, as the volume says: no backup of it is made\n")
	case vv.Class != "pinned":
		fmt.Fprintf(w, "  backup    on, every %s, keep %d; class %s has no way to be backed up yet, so nothing backs it up\n", every, vv.Keep, vv.Class)
	case vv.Target == nil:
		fmt.Fprintf(w, "  backup    on, every %s, keep %d; no backup target is declared, so its data is on one disk only (W0302)\n", every, vv.Keep)
	default:
		fmt.Fprintf(w, "  backup    on, every %s, keep %d, to %s, in repository %s\n", every, vv.Keep, vv.Target.Address, vv.Repository)
		if idle {
			fmt.Fprintf(w, "            nothing takes a backup yet: controller:backups is not running in this release\n")
		}
	}
	if len(vv.Set) > 1 { // its backup set (release 13, T1)
		var names, nodes []string
		for _, m := range vv.Set {
			if names = append(names, m.Name); m.Node != "" && !slices.Contains(nodes, m.Node) {
				nodes = append(nodes, m.Node)
			}
		}
		fmt.Fprintf(w, "  set       backed up together with the volumes of its set: %s\n", strings.Join(names, ", "))
		if slices.Sort(nodes); len(nodes) > 1 {
			fmt.Fprintf(w, "            the set spans nodes %s: each node's part is backed up at its own instant, not one\n", strings.Join(nodes, " and "))
		}
	}
	rec := vv.Record
	if rec == nil || rec.Newest == "" {
		fmt.Fprintf(w, "  newest    none: no good backup of it is recorded\n")
	} else {
		fmt.Fprintf(w, "  newest    %s, taken %s%s, %s; the target listed %d backups of it\n",
			rec.Newest, rec.NewestAt, ago(rec.NewestAt, vv.NowMs), diag.Bytes(rec.NewestBytes), rec.Listed)
	}
	switch {
	case vv.Backup == "off":
		fmt.Fprintf(w, "  next due  none: backup is off\n")
	case vv.Class != "pinned" || vv.Target == nil:
		fmt.Fprintf(w, "  next due  none: nothing backs it up\n")
	case rec != nil && rec.DueMs > 0:
		at := time.UnixMilli(rec.DueMs).UTC()
		d := time.Duration(rec.DueMs-vv.NowMs) * time.Millisecond
		rel := "in " + d.Round(time.Second).String()
		if d < 0 {
			rel = "overdue by " + (-d).Round(time.Second).String()
		}
		fmt.Fprintf(w, "  next due  %s (%s)\n", at.Format(time.RFC3339), rel)
	case idle:
		fmt.Fprintf(w, "  next due  none: controller:backups is not running\n")
	default:
		fmt.Fprintf(w, "  next due  none yet: the first run is ordered once a node has made the volume\n")
	}
	if rec != nil && rec.Failures > 0 {
		fmt.Fprintf(w, "  failures  %d in a row; the node said: %s\n", rec.Failures, rec.LastError)
	}
	if rec != nil && rec.MadeFrom != "" {
		by := "written by store " + rec.MadeFromStore
		if rec.MadeFromStore == "" || rec.MadeFromStore == "none" {
			by = "which names no store that wrote it"
		}
		fmt.Fprintf(w, "  made from backup %s, taken %s, %s\n", rec.MadeFrom, rec.MadeFromAt, by)
	}
}

// ago is " (D ago)" for an RFC 3339 time against now in ms, or "" when it does not parse.
func ago(at string, nowMs int64) string {
	t, err := time.Parse(time.RFC3339, at)
	if err != nil {
		return ""
	}
	return fmt.Sprintf(" (%s ago)", (time.Duration(nowMs-t.UnixMilli()) * time.Millisecond).Round(time.Second))
}
