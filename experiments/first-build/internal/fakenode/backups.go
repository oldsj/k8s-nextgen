package fakenode

import (
	"cmp"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

// The fake node's backup runs (plans/lose-the-machine.md, L1). It takes no backup: it answers
// each backup order it is sent from a script, DIR/backup-script, read when the node first sees
// the run. The file's first line is one of:
//
//	done            the run is done with a new backup, which the target lists (the default,
//	                and what a missing or empty file means)
//	done-unlisted   the run is done, and the target does not list its backup
//	failed:LINE     the run failed, and LINE is its error
//	nothing         the node never answers the run
//
// A line after the first, "volume NAME ANSWER", gives the answer for the volume NAME alone, with
// ANSWER one of the four above (release 13, T1: one member of a set fails).
//
// A backup set (release 13, T1): orders in one Assign that carry the same run and name a set
// are one run at one instant, and each member's report carries the set and the one time. A run
// alone is answered at its own instant, so two runs alone in one Assign have two times. The
// first Assign that names a run fixes the volumes it backs up: an order of that run for another
// volume in a later Assign is never answered. Each set run is written once to DIR/sets as "set
// SET run RUN taken TIME volumes NAME...".
//
// A run is reported in every report while its order is in the Assign, and forgotten when the
// order is gone, as protocol 14 asks. Each volume's listed count is kept in memory: a fake node
// restarted starts it again from zero. With a fake backup target (restore.go), a run answered
// done is checked and written there instead, and listed is what the target holds.
const FileBackupScript = "backup-script"

// FileSets is where the fake node notes each set run it begins.
const FileSets = "sets"

// runKey is one volume's part of a run: the orders of a set share the lead's run.
type runKey struct{ run, vol ident.ID }

type backupState struct {
	runs   map[runKey]nodeproto.BackupRun // each run whose order is in the last Assign, by volume
	silent map[runKey]bool                // runs the script said never to answer
	begun  map[ident.ID]bool              // runs answered for some volume, whose volumes are fixed
	listed map[ident.ID]int64             // each volume's backups that the "target" lists
	noted  map[ident.ID]bool              // runs written to DIR/orders
	sig    string                         // the runs at the last Changed
}

// backupAnswer reads the script's answer for a new run of the volume named volume.
func (n *Node) backupAnswer(volume string) string {
	b, err := os.ReadFile(filepath.Join(n.Dir, FileBackupScript))
	if err != nil {
		return "done"
	}
	lines := strings.Split(string(b), "\n")
	answer := strings.TrimSpace(lines[0])
	if answer == "" || strings.HasPrefix(answer, "volume ") {
		answer = "done"
	}
	for _, l := range lines {
		if f := strings.SplitN(strings.TrimSpace(l), " ", 3); len(f) == 3 && f[0] == "volume" && f[1] == volume {
			answer = strings.TrimSpace(f[2])
		}
	}
	return answer
}

// syncBackups answers each backup order among vols that is new, and forgets each run whose
// order is gone.
func (n *Node) syncBackups(vols []nodeproto.Volume, now time.Time) {
	bs := &n.backups
	if bs.runs == nil {
		bs.runs, bs.silent, bs.begun = map[runKey]nodeproto.BackupRun{}, map[runKey]bool{}, map[ident.ID]bool{}
		bs.listed, bs.noted = map[ident.ID]int64{}, map[ident.ID]bool{}
	}
	ordered := map[ident.ID]bool{}
	restoreOrdered(vols, ordered) // restore.go
	target := n.target()
	begunNow := map[ident.ID][]string{} // runs begun in this Assign, with the volumes they back up
	last := now
	for _, v := range vols {
		o := v.Backup
		if o == nil || o.Run.IsZero() {
			continue
		}
		ordered[o.Run] = true
		k := runKey{o.Run, v.ID}
		if _, ok := bs.runs[k]; ok || bs.silent[k] {
			continue
		}
		if _, here := begunNow[o.Run]; bs.begun[o.Run] && !here {
			continue // a run begun in an earlier Assign takes no new volume
		}
		bs.begun[o.Run] = true
		begunNow[o.Run] = append(begunNow[o.Run], v.Name)
		// A set's members share one instant; a run alone has its own.
		at := now
		if o.Set == nil {
			if at = time.Now(); !at.After(last) {
				at = last.Add(time.Millisecond)
			}
			last = at
		}
		r := nodeproto.BackupRun{Volume: v.ID, Run: o.Run, Order: "backup", Set: o.Set}
		switch answer := n.backupAnswer(v.Name); {
		case answer == "nothing":
			bs.silent[k] = true
			continue
		case strings.HasPrefix(answer, "failed:"):
			r.State, r.Error = "failed", strings.TrimSpace(strings.TrimPrefix(answer, "failed:"))
		case answer == "done-unlisted":
			r.State, r.Backup, r.TakenAt, r.SizeBytes = "done", backupID(), at.UTC().Format(time.RFC3339Nano), 4096
			r.Store = o.Store
		case target != "":
			n.targetRun(target, v, &r, at) // restore.go: the tag check, then the write
		default:
			bs.listed[v.ID]++
			r.State, r.Backup, r.TakenAt, r.SizeBytes, r.Listed = "done", backupID(), at.UTC().Format(time.RFC3339Nano), 4096, bs.listed[v.ID]
			r.Store = o.Store
		}
		bs.runs[k] = r
	}
	n.noteSets(vols, begunNow, now)
	for k := range bs.runs {
		if !ordered[k.run] {
			delete(bs.runs, k)
		}
	}
	for k := range bs.silent {
		if !ordered[k.run] {
			delete(bs.silent, k)
		}
	}
	for id := range bs.begun {
		if !ordered[id] {
			delete(bs.begun, id)
		}
	}
	for id := range bs.noted {
		if !ordered[id] {
			delete(bs.noted, id)
		}
	}
}

// noteSets appends a line to DIR/sets for each set run begun in this Assign.
func (n *Node) noteSets(vols []nodeproto.Volume, begun map[ident.ID][]string, at time.Time) {
	var b strings.Builder
	for _, v := range vols {
		if o := v.Backup; o != nil && o.Set != nil && len(begun[o.Run]) > 0 {
			fmt.Fprintf(&b, "set %s run %s taken %s volumes %s\n", *o.Set, o.Run, at.UTC().Format(time.RFC3339Nano), strings.Join(begun[o.Run], " "))
			delete(begun, o.Run)
		}
	}
	if b.Len() == 0 {
		return
	}
	if f, err := os.OpenFile(filepath.Join(n.Dir, FileSets), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644); err == nil {
		f.WriteString(b.String())
		f.Close()
	}
}

// backupID is a new backup's identifier, as restic gives one: 64 hex digits.
func backupID() string {
	b := make([]byte, 32)
	rand.Read(b)
	return hex.EncodeToString(b)
}

// BackupRuns is every run the node answers, for its report, by run and then volume.
func (n *Node) BackupRuns() []nodeproto.BackupRun {
	out := make([]nodeproto.BackupRun, 0, len(n.backups.runs))
	for _, r := range n.backups.runs {
		out = append(out, r)
	}
	slices.SortFunc(out, func(a, b nodeproto.BackupRun) int {
		return cmp.Or(strings.Compare(a.Run.String(), b.Run.String()), strings.Compare(a.Volume.String(), b.Volume.String()))
	})
	return out
}

// backupsChanged says whether the runs differ from the last call's.
func (n *Node) backupsChanged() bool {
	b, _ := json.Marshal(n.BackupRuns())
	s := string(b)
	if n.backups.sig == "" {
		n.backups.sig = "[]" // none before the first call
	}
	changed := s != n.backups.sig
	n.backups.sig = s
	return changed
}
