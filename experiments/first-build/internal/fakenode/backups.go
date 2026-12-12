package fakenode

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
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
// A run is reported in every report while its order is in the Assign, and forgotten when the
// order is gone, as protocol 14 asks. Each volume's listed count is kept in memory: a fake node
// restarted starts it again from zero. With a fake backup target (restore.go), a run answered
// done is checked and written there instead, and listed is what the target holds.
const FileBackupScript = "backup-script"

type backupState struct {
	runs   map[ident.ID]nodeproto.BackupRun // each run whose order is in the last Assign
	silent map[ident.ID]bool                // runs the script said never to answer
	listed map[ident.ID]int64               // each volume's backups that the "target" lists
	noted  map[ident.ID]bool                // runs written to DIR/orders
	sig    string                           // the runs at the last Changed
}

// backupAnswer reads the script's answer for a new run.
func (n *Node) backupAnswer() string {
	b, err := os.ReadFile(filepath.Join(n.Dir, FileBackupScript))
	if err != nil {
		return "done"
	}
	line, _, _ := strings.Cut(string(b), "\n")
	if line = strings.TrimSpace(line); line == "" {
		return "done"
	}
	return line
}

// syncBackups answers each backup order among vols that is new, and forgets each run whose
// order is gone.
func (n *Node) syncBackups(vols []nodeproto.Volume, now time.Time) {
	bs := &n.backups
	if bs.runs == nil {
		bs.runs, bs.silent, bs.listed, bs.noted = map[ident.ID]nodeproto.BackupRun{}, map[ident.ID]bool{}, map[ident.ID]int64{}, map[ident.ID]bool{}
	}
	ordered := map[ident.ID]bool{}
	restoreOrdered(vols, ordered) // restore.go
	target := n.target()
	for _, v := range vols {
		o := v.Backup
		if o == nil || o.Run.IsZero() {
			continue
		}
		ordered[o.Run] = true
		if _, ok := bs.runs[o.Run]; ok || bs.silent[o.Run] {
			continue
		}
		r := nodeproto.BackupRun{Volume: v.ID, Run: o.Run, Order: "backup"}
		switch answer := n.backupAnswer(); {
		case answer == "nothing":
			bs.silent[o.Run] = true
			continue
		case strings.HasPrefix(answer, "failed:"):
			r.State, r.Error = "failed", strings.TrimSpace(strings.TrimPrefix(answer, "failed:"))
		case answer == "done-unlisted":
			r.State, r.Backup, r.TakenAt, r.SizeBytes = "done", backupID(), now.UTC().Format(time.RFC3339Nano), 4096
			r.Store = o.Store
		case target != "":
			n.targetRun(target, v, &r, now) // restore.go: the tag check, then the write
		default:
			bs.listed[v.ID]++
			r.State, r.Backup, r.TakenAt, r.SizeBytes, r.Listed = "done", backupID(), now.UTC().Format(time.RFC3339Nano), 4096, bs.listed[v.ID]
			r.Store = o.Store
		}
		bs.runs[o.Run] = r
	}
	for id := range bs.runs {
		if !ordered[id] {
			delete(bs.runs, id)
		}
	}
	for id := range bs.silent {
		if !ordered[id] {
			delete(bs.silent, id)
		}
	}
	for id := range bs.noted {
		if !ordered[id] {
			delete(bs.noted, id)
		}
	}
}

// backupID is a new backup's identifier, as restic gives one: 64 hex digits.
func backupID() string {
	b := make([]byte, 32)
	rand.Read(b)
	return hex.EncodeToString(b)
}

// BackupRuns is every run the node answers, for its report, in the order of their identifiers.
func (n *Node) BackupRuns() []nodeproto.BackupRun {
	out := make([]nodeproto.BackupRun, 0, len(n.backups.runs))
	for _, r := range n.backups.runs {
		out = append(out, r)
	}
	slices.SortFunc(out, func(a, b nodeproto.BackupRun) int { return strings.Compare(a.Run.String(), b.Run.String()) })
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
