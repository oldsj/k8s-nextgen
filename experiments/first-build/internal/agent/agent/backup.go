//go:build linux

package agent

// The node's half of a volume's backup (plans/lose-the-machine.md, L3). For one order: take an
// LVM snapshot of the volume, mount it read-only at a path fixed by the volume's label, run
// restic over its data directory with the ordering store's identity and the root key's
// identifier as tags, ask the target on a new connection for the backup by its identifier,
// unmount and remove the snapshot, and report. The repository's address, the credential and
// the volume's key are held in memory and given to restic down pipes (internal/restic): none is
// written to disk, logged or reported.
//
// One run at a time on a node: a run holds DIR/backup.lock for its length. A run's record,
// DIR/backup-runs/RUN.json, is written when it starts and when it ends, and kept until a
// report has carried it and the control plane's Assign no longer orders it. At the agent's
// start, with no run holding the lock, a record still "running" is a run that was cut: it is
// marked failed, and every snapshot in the group and every mount under BackupBase is removed,
// after any process still working in one (a restic orphaned by the kill) is ended.
//
// A run is withdrawn by its order's absence from the next set the node is sent: one still
// running then is stopped where it is, and cleaned as a failed run is (BackupJob.Withdrawn).
//
// `nextgen agent backup` runs one backup with the same code and needs no control plane; its
// records go to DIR/backup-runs-by-hand, which the agent cleans the same way and never reports.

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/agent/state"
	"github.com/oldsj/k8s-nextgen/internal/agent/volume"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/restic"
)

// BackupBase is where a volume's snapshot is mounted for a run, at BackupBase/LABEL. The path is
// the same for every run of a volume, on any machine, so restic finds the volume's last backup
// as the parent and reads only the files that changed. It is on /run, so a boot clears it.
const BackupBase = "/run/nextgen/backup"

// The record directories under the agent's state directory.
const (
	runsDir       = "backup-runs"         // ordered runs, reported
	runsByHandDir = "backup-runs-by-hand" // `nextgen agent backup`, never reported
	cutWords      = "the run was cut: the process running it stopped before it ended; its snapshot was removed at the next start"
)

// BackupJob is one backup run.
type BackupJob struct {
	Dir     string   // the agent's state directory: the run's record, the lock, restic's cache
	ByHand  bool     // `nextgen agent backup`: the record goes to runsByHandDir
	VG      string   // the node's volume group
	Volume  ident.ID // the volume's identity: its logical volume is ngv-ID
	Name    string   // the volume's label, "home/pg-data"
	Run     ident.ID
	Repo    restic.Repo // the volume's repository, the credential and the key; CacheDir defaults to DIR/restic-cache
	Store   string      // the identity of the store that orders the run, a tag of the backup
	KeyID   string      // the root key's identifier, a tag of the backup
	Restic  string      // restic's path; "" for restic on PATH
	Timeout time.Duration
	Wait    bool // wait for a run that holds the lock; else refuse at once
	Logf    func(format string, args ...any)

	// Continues is the store whose backups this store carries on from (the order's continues,
	// set by `nextgen backup continue`): its newest backup does not stop the run.
	Continues string

	// Withdrawn, for a run the control plane ordered, is closed when the run's order leaves the
	// node's set (backupAssign). The run is then stopped where it is: restic is killed, the
	// snapshot is unmounted and removed, and the run ends failed with nothing reported done, so
	// a backup made under a hold does not reach the target (plans/release-11.md, "Build log: the
	// node stops a withdrawn backup"). Once restic has named a backup it is at the target, which
	// is append-only, and the run ends as it would have. Nil for a run by hand.
	Withdrawn <-chan struct{}
}

// withdrawn says whether the run's order has left the node's set.
func (j *BackupJob) withdrawn() bool {
	select {
	case <-j.Withdrawn:
		return true
	default:
		return false
	}
}

// withdrawnWords is the stopped run's line, for its report and its record: "while" says how far
// it was.
func withdrawnWords(while string) string {
	return "withdrawn: the run's order left this node's set, and the node stopped the run while " + while + ", before restic named a backup"
}

func (j *BackupJob) logf(format string, args ...any) {
	if j.Logf != nil {
		j.Logf(format, args...)
	}
}

func (j *BackupJob) recordPath() string {
	d := runsDir
	if j.ByHand {
		d = runsByHandDir
	}
	return filepath.Join(j.Dir, d, j.Run.String()+".json")
}

// BackupMount is where the snapshot of the volume labelled name is mounted for a run. A label
// that is not a volume's name as the Assign gives it is replaced by the identity.
func BackupMount(name string, id ident.ID) string {
	ok := name != "" && strings.Trim(name, "abcdefghijklmnopqrstuvwxyz0123456789-/") == "" &&
		!strings.HasPrefix(name, "/") && !strings.HasSuffix(name, "/") && !strings.Contains(name, "//")
	if !ok {
		name = id.String()
	}
	return filepath.Join(BackupBase, name)
}

// RepoKey reads an order's key: 64 hex digits, 32 bytes.
func RepoKey(s string) ([]byte, error) {
	k, err := hex.DecodeString(s)
	if err != nil || len(k) != 32 {
		return nil, errors.New("the order's repository key is not 64 hex digits")
	}
	return k, nil
}

// lockBackups takes the node's backup lock, waiting for it when wait is set. The lock goes
// with the process: a kill releases it, and a child does not inherit it.
func lockBackups(dir string, wait bool) (*os.File, error) {
	f, err := os.OpenFile(filepath.Join(dir, "backup.lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, err
	}
	how := syscall.LOCK_EX
	if !wait {
		how |= syscall.LOCK_NB
	}
	if err := syscall.Flock(int(f.Fd()), how); err != nil {
		f.Close()
		return nil, errors.New("another backup run holds this node's backup lock")
	}
	return f, nil
}

// RunBackup runs one backup and returns its report. It never returns an error: a failure is
// the report's state and line, which hold no secret, no file's name and nothing of the volume's
// contents.
func RunBackup(j BackupJob) nodeproto.BackupRun {
	r := nodeproto.BackupRun{Volume: j.Volume, Run: j.Run, Order: "backup", State: "running", Store: j.Store}
	fail := func(format string, a ...any) nodeproto.BackupRun {
		r.State, r.Error = "failed", fmt.Sprintf(format, a...)
		j.logf("backup run %s of %s: failed: %s", j.Run, j.Name, r.Error)
		writeRunRecord(j.recordPath(), r)
		return r
	}
	if err := os.MkdirAll(filepath.Dir(j.recordPath()), 0o700); err != nil {
		return fail("making the run's record: %v", err)
	}
	// stopped ends a run whose order was withdrawn, where it is (BackupJob.Withdrawn): a process
	// still working in the snapshot is ended, the snapshot is unmounted and removed as a failed
	// run's is, and one line says how far the run was.
	t0 := time.Now()
	while := "it waited for the node's backup lock"
	var mnt string
	var release func() error
	stopped := func() nodeproto.BackupRun {
		left := "nothing of it is left on the node"
		if mnt != "" {
			killUnder(mnt)
		}
		if release != nil {
			if err := release(); err != nil {
				left = "cleaning up: " + err.Error()
			} else {
				left = "its snapshot is unmounted and removed"
			}
		}
		r.State, r.Error = "failed", withdrawnWords(while)
		writeRunRecord(j.recordPath(), r)
		j.logf("backup run %s of %s: withdrawn and stopped while %s, %.1f s after it began: its order left this node's set; restic named no backup, the run is reported failed, and %s",
			j.Run, j.Name, while, time.Since(t0).Seconds(), left)
		return r
	}
	lk, err := lockBackups(j.Dir, j.Wait)
	if err != nil {
		return fail("%v", err)
	}
	defer lk.Close()
	cleanBackupsLocked(j.Dir, j.VG, j.Logf)
	if err := writeRunRecord(j.recordPath(), r); err != nil {
		return fail("recording the run: %v", err)
	}
	if j.withdrawn() {
		return stopped()
	}
	j.logf("backup run %s of %s: started", j.Run, j.Name)
	tool, err := restic.Find(j.Restic)
	if err != nil {
		return fail("%v", err)
	}
	lvm := volume.LVM{VG: j.VG}
	id := j.Volume.String()
	while = "it made the snapshot"
	// The backup's time is the instant its data is from: read just before the snapshot is made,
	// given to restic as the backup's time (restic.BackupAt), and recorded as the run's TakenAt,
	// so the target's listing, `backup list`, the store's record and a restore's plan say one
	// time. The error is on one side only: the snapshot is made after this instant, by the
	// checks Snapshot runs and lvcreate's suspend, so the time is never later than the data. A
	// write in that stretch is in the backup though it is after the stated time; none at or
	// before the stated time is missing from it. restic's own time, which it stamps when it
	// starts, was 2 to 4 s later than the data (plans/one-application.md, "Build log: R, the
	// check and its fix").
	at := time.Now().UTC()
	dev, err := lvm.Snapshot(id)
	if err != nil {
		if dev != "" {
			lvm.RemoveSnapshot(id)
		}
		if j.withdrawn() {
			return stopped()
		}
		return fail("%v", err)
	}
	mnt = BackupMount(j.Name, j.Volume)
	// release unmounts and removes the snapshot, once, and says whether it filled.
	released := false
	release = func() error {
		if released {
			return nil
		}
		released = true
		uerr := volume.Unmount(mnt)
		filled, ferr := lvm.SnapshotFilled(id)
		rerr := lvm.RemoveSnapshot(id)
		switch {
		case uerr != nil:
			return fmt.Errorf("unmounting the snapshot: %v", uerr)
		case rerr != nil:
			return fmt.Errorf("removing the snapshot: %v", rerr)
		case ferr != nil:
			return fmt.Errorf("reading the snapshot's state: %v", ferr)
		case filled:
			return fmt.Errorf("the snapshot filled during the run (it had %d bytes for the volume's changes): what was read is not the volume at one instant, and the backup is not counted; give the group more free room", volume.SnapNeed(mustSize(lvm, id)))
		}
		return nil
	}
	defer release()
	while = "it mounted the snapshot"
	if err := volume.MountRO(dev, mnt); err != nil {
		if j.withdrawn() {
			return stopped()
		}
		return fail("%v", err)
	}
	data := filepath.Join(mnt, volume.DataDir)
	if fi, err := os.Lstat(data); err != nil || !fi.IsDir() {
		return fail("the volume holds no data directory: nothing to back up")
	}
	timeout := j.Timeout
	if timeout <= 0 {
		timeout = 6 * time.Hour
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	// sctx bounds every restic run until a backup is named: it also ends when the order is
	// withdrawn, and restic is then killed where it is (internal/restic). The list after the
	// backup is named runs under ctx alone.
	sctx, stop := context.WithCancel(ctx)
	defer stop()
	if j.Withdrawn != nil {
		go func() {
			select {
			case <-j.Withdrawn:
				stop()
			case <-sctx.Done():
			}
		}()
	}
	if j.withdrawn() {
		return stopped()
	}
	repo := j.Repo
	if repo.CacheDir == "" {
		repo.CacheDir = filepath.Join(j.Dir, "restic-cache")
	}
	c := &restic.Client{Tool: tool, Repo: repo}
	while = "it opened the volume's repository at the target"
	made, err := c.Ensure(sctx)
	if err != nil {
		if j.withdrawn() {
			return stopped()
		}
		return fail("%v", err)
	}
	if made {
		j.logf("backup run %s of %s: made the volume's repository at the target", j.Run, j.Name)
	}
	if err := c.Unlock(sctx); err != nil {
		if j.withdrawn() {
			return stopped()
		}
		return fail("%v", err)
	}
	// One writer (L6): when the newest backup at the repository was written by another store,
	// one this store does not carry on from, nothing is sent. The report names that store, its
	// backup and when it was taken, and the control plane opens [other-writer] on it.
	if !made {
		while = "it read the target's backups before the run"
		ss, err := c.Snapshots(sctx)
		if err != nil {
			if j.withdrawn() {
				return stopped()
			}
			return fail("listing the target's backups before the run: %v", err)
		}
		if n, other := otherWriter(ss, j.Store, j.Continues); other {
			ns, at := tagValue(n.Tags, "store"), n.Time.UTC().Format(time.RFC3339Nano)
			r.Store, r.Backup, r.TakenAt = ns, n.ID, at
			return fail("the newest backup of %s at the target was written by store %s at %s, and this store does not carry on from it; nothing was sent", j.Name, ns, at)
		}
	}
	store := j.Store
	if store == "" {
		store = "none"
	}
	tags := []string{"store=" + store, "key=" + j.KeyID, "volume=" + j.Name}
	if t := topTag(data); t != "" {
		tags = append(tags, t) // restic keeps no owner or mode for the directory it runs in (L5)
	}
	// An empty volume (bakL6b): restic 0.16 saves no backup of an empty directory ("snapshot is
	// empty", exit 1), so a new volume's every run would fail until its app writes. Its backup
	// is then one empty marker file, from a folder of the agent's, tagged empty=1: a backup the
	// target lists, which a restore reads as "the volume held nothing" and restores as an empty
	// data directory with the owner and mode the top tag keeps.
	src, empty := data, false
	if ents, err := os.ReadDir(data); err == nil && len(ents) == 0 {
		src, empty = filepath.Join(j.Dir, "backup-empty", j.Run.String()), true
		if err := os.MkdirAll(src, 0o700); err != nil {
			return fail("making the empty volume's marker: %v", err)
		}
		defer os.RemoveAll(src)
		if err := os.WriteFile(filepath.Join(src, EmptyMarker), nil, 0o600); err != nil {
			return fail("making the empty volume's marker: %v", err)
		}
		tags = append(tags, "empty=1")
	}
	while = "restic sent the volume's data to the target"
	if j.withdrawn() {
		return stopped()
	}
	sum, err := c.BackupAt(sctx, src, tags, at)
	if err != nil {
		if j.withdrawn() {
			return stopped()
		}
		return fail("%v", err)
	}
	// From here the backup is at the target, which is append-only: a withdrawal now is too late,
	// and the run ends as ordered. The control plane does not take its report.
	if j.withdrawn() {
		j.logf("backup run %s of %s: withdrawn after restic named backup %s, %.1f s after it began: the backup stays at the target, and the run ends as ordered",
			j.Run, j.Name, short(sum.ID), time.Since(t0).Seconds())
	}
	if err := release(); err != nil {
		return fail("%v", err)
	}
	// Good: the target lists it, asked again on a new connection (a new restic process).
	ss, err := c.Snapshots(ctx)
	if err != nil {
		return fail("the backup %s was sent, and listing the target's backups then failed: %v", short(sum.ID), err)
	}
	var got *restic.Snapshot
	for i := range ss {
		if ss[i].ID == sum.ID {
			got = &ss[i]
		}
	}
	if got == nil {
		return fail("the backup %s was sent, and the target does not list it", short(sum.ID))
	}
	if !got.Time.Equal(at) {
		// A restic that did not take the time it was given: the store records the instant the
		// data is from all the same, and the line says the target lists another.
		j.logf("backup run %s of %s: the target lists backup %s at %s, not at %s, the instant before its snapshot, which is the time recorded",
			j.Run, j.Name, short(sum.ID), got.Time.UTC().Format(time.RFC3339Nano), at.Format(time.RFC3339Nano))
	}
	r.State, r.Backup, r.TakenAt, r.SizeBytes, r.Listed = "done", sum.ID, at.Format(time.RFC3339Nano), sum.BytesAdded, int64(len(ss))
	writeRunRecord(j.recordPath(), r)
	if empty {
		j.logf("backup run %s of %s: done: backup %s records the volume empty: its data directory held nothing, and one empty marker file was sent in its place; %d backups listed at the target, %.1f s (restic %s)",
			j.Run, j.Name, short(sum.ID), len(ss), time.Since(t0).Seconds(), tool.Version)
		return r
	}
	j.logf("backup run %s of %s: done: backup %s, %d bytes added of %d read, %d backups listed at the target, %.1f s (restic %s)",
		j.Run, j.Name, short(sum.ID), sum.BytesAdded, sum.BytesProcessed, len(ss), time.Since(t0).Seconds(), tool.Version)
	return r
}

// EmptyMarker is the one file of the backup of an empty volume, tagged empty=1. A restore makes
// the data directory empty and does not restore it; restic's own restore of that backup gives
// this one empty file.
const EmptyMarker = ".nextgen-empty-volume"

// otherWriter is the one-writer check: the newest backup in ss, and whether its store tag names
// a store other than store, other than continues, and other than "none" or nothing (a backup
// no store wrote, such as one made by hand with no --store, stops no one).
func otherWriter(ss []restic.Snapshot, store, continues string) (*restic.Snapshot, bool) {
	n, _ := pickBackup(ss, "newest")
	if n == nil {
		return nil, false
	}
	switch s := tagValue(n.Tags, "store"); {
	case s == "" || s == "none" || s == store:
		return n, false
	case continues != "" && s == continues:
		return n, false
	}
	return n, true
}

func mustSize(l volume.LVM, id string) int64 {
	n, _ := l.Size(id)
	return n
}

func short(id string) string {
	if len(id) > 8 {
		return id[:8]
	}
	return id
}

func writeRunRecord(path string, r nodeproto.BackupRun) error {
	return state.WriteJSON(path, r)
}

func readRunRecords(dir string) map[ident.ID]nodeproto.BackupRun {
	out := map[ident.ID]nodeproto.BackupRun{}
	ents, _ := os.ReadDir(dir)
	for _, e := range ents {
		if !strings.HasSuffix(e.Name(), ".json") || strings.HasPrefix(e.Name(), ".") {
			continue
		}
		var r nodeproto.BackupRun
		b, err := os.ReadFile(filepath.Join(dir, e.Name()))
		if err != nil || json.Unmarshal(b, &r) != nil {
			continue
		}
		out[r.Run] = r
	}
	return out
}

// CleanBackups is the agent's start: when no run holds the lock, it marks each record of a run
// that was cut as failed, and removes what a cut run left (cleanBackupsLocked). It returns the
// runs it marked.
func CleanBackups(dir, vg string, logf func(string, ...any)) []nodeproto.BackupRun {
	lk, err := lockBackups(dir, false)
	if err != nil {
		return nil // a run is live: what is there is its own
	}
	defer lk.Close()
	return cleanBackupsLocked(dir, vg, logf)
}

func cleanBackupsLocked(dir, vg string, logf func(string, ...any)) []nodeproto.BackupRun {
	if logf == nil {
		logf = func(string, ...any) {}
	}
	var cut []nodeproto.BackupRun
	for _, d := range []string{runsDir, runsByHandDir} {
		for _, r := range readRunRecords(filepath.Join(dir, d)) {
			if r.State != "running" {
				continue
			}
			r.State, r.Error = "failed", cutWords
			if r.Order == "restore" {
				r.Error = restoreCutWords
			}
			if err := writeRunRecord(filepath.Join(dir, d, r.Run.String()+".json"), r); err != nil {
				logf("backup run %s: marking it failed: %v", r.Run, err)
				continue
			}
			logf("%s run %s of volume %s: failed: %s", r.Order, r.Run, r.Volume, r.Error)
			cut = append(cut, r)
		}
	}
	// A process still working under a snapshot's mount holds it: a restic orphaned when the
	// process that ran it was killed. It is ended first.
	if n := killUnder(BackupBase); n > 0 {
		logf("backup: ended %d processes left working in a snapshot of a cut run", n)
	}
	for _, m := range volume.MountsUnder(BackupBase) {
		if err := volume.Unmount(m); err != nil {
			logf("backup: unmounting %s, left by a cut run: %v", m, err)
		} else {
			logf("backup: unmounted %s, left by a cut run", m)
		}
	}
	if vg != "" {
		lvm := volume.LVM{VG: vg}
		if lvm.Check() == nil {
			ids, _ := lvm.Snapshots()
			for _, id := range ids {
				if err := lvm.RemoveSnapshot(id); err != nil {
					logf("backup: removing the snapshot %s/%s%s, left by a cut run: %v", vg, volume.SnapPrefix, id, err)
				} else {
					logf("backup: removed the snapshot %s/%s%s, left by a cut run", vg, volume.SnapPrefix, id)
				}
			}
		}
	}
	// Empty directories under the base, deepest first.
	var dirs []string
	filepath.WalkDir(BackupBase, func(p string, d os.DirEntry, err error) error {
		if err == nil && d.IsDir() && p != BackupBase {
			dirs = append(dirs, p)
		}
		return nil
	})
	for i := len(dirs) - 1; i >= 0; i-- {
		os.Remove(dirs[i])
	}
	return cut
}

// killUnder ends, with SIGKILL, every process whose working directory is at or below dir, and
// waits up to 5 s for them to go. It returns how many it signalled.
func killUnder(dir string) int {
	ents, _ := os.ReadDir("/proc")
	var pids []int
	for _, e := range ents {
		pid, err := strconv.Atoi(e.Name())
		if err != nil || pid == os.Getpid() {
			continue
		}
		cwd, err := os.Readlink(filepath.Join("/proc", e.Name(), "cwd"))
		if err != nil {
			continue
		}
		cwd = strings.TrimSuffix(cwd, " (deleted)")
		if cwd == dir || strings.HasPrefix(cwd, dir+"/") {
			if syscall.Kill(pid, syscall.SIGKILL) == nil {
				pids = append(pids, pid)
			}
		}
	}
	for end := time.Now().Add(5 * time.Second); time.Now().Before(end); time.Sleep(50 * time.Millisecond) {
		left := 0
		for _, p := range pids {
			if syscall.Kill(p, 0) == nil {
				left++
			}
		}
		if left == 0 {
			break
		}
	}
	return len(pids)
}

// ---- the agent's side: orders from the Assign, runs in the report ----

// backups is the agent's ordered runs, by run.
type backups struct {
	mu      sync.Mutex
	runs    map[ident.ID]*runEntry
	ordered map[ident.ID]bool // the runs the last Assign orders
}

// backupHold is how long an ordered run waits for its volume to be made on this node. The
// control plane orders a new volume's first run as soon as the volume is placed, so the order
// often comes in the same Assign as the volume, while the agent is still making it (lvcreate,
// mkfs, the mount): the run waits rather than fail and leave the volume without a backup until
// the next order, up to an hour later. A volume this agent could not make, or set aside, or one
// the Assign no longer holds, fails at once, as does one not made within this time.
const backupHold = 5 * time.Minute

type runEntry struct {
	r    nodeproto.BackupRun
	sent bool // a report has carried the run as it is now
	// withdraw is closed when an ordered backup's order leaves the node's set while the run is
	// running (backupAssign): the run stops where it is (BackupJob.Withdrawn). Nil for a restore
	// and for a run read from its record at the start.
	withdraw chan struct{}
	gone     bool // withdraw is closed
}

// backupStart cleans what a cut run left and loads the records of ordered runs, before the
// first report. It runs once, at the agent's start.
func (ag *Agent) backupStart() {
	ag.bk = &backups{runs: map[ident.ID]*runEntry{}}
	CleanBackups(ag.o.Dir, ag.o.VolumeGroup, ag.logf)
	for id, r := range readRunRecords(filepath.Join(ag.o.Dir, runsDir)) {
		ag.bk.runs[id] = &runEntry{r: r}
	}
}

// backupAssign takes the Assign's volumes: a backup order not yet known starts a run; a run still
// running whose order the set no longer carries is withdrawn, and is stopped where it is; a run
// that has ended, has been reported, and is no longer ordered is let go, with its record. The
// set is every order the control plane holds for the node: an order is withdrawn only by its
// absence.
func (ag *Agent) backupAssign(vols []nodeproto.Volume) {
	ordered := map[ident.ID]bool{}
	ag.bk.mu.Lock()
	defer ag.bk.mu.Unlock()
	for _, x := range vols {
		if x.Restore != nil {
			ordered[x.Restore.Run] = true // a restore runs from vols.ready (restore.go); its record is kept while ordered
		}
		o := x.Backup
		if o == nil || x.State != "active" {
			continue
		}
		ordered[o.Run] = true
		if _, ok := ag.bk.runs[o.Run]; ok {
			continue
		}
		e := &runEntry{r: nodeproto.BackupRun{Volume: x.ID, Run: o.Run, Order: "backup", State: "running", Store: o.Store}, withdraw: make(chan struct{})}
		ag.bk.runs[o.Run] = e
		go ag.backupRun(x, *o, e)
	}
	for id, e := range ag.bk.runs {
		if !ordered[id] && e.r.State == "running" && e.withdraw != nil && !e.gone {
			e.gone = true
			close(e.withdraw)
		}
		if !ordered[id] && e.r.State != "running" && e.sent {
			delete(ag.bk.runs, id)
			os.Remove(filepath.Join(ag.o.Dir, runsDir, id.String()+".json"))
		}
	}
	ag.bk.ordered = ordered
}

// volMade waits while the volume id is in the node's Assign, active, and neither made, missing
// nor aside on this node yet, and while run is still ordered, for at most backupHold. It
// returns the volume's state then, and how long it waited (0 when it did not).
func (ag *Agent) volMade(id, run ident.ID) (string, time.Duration) {
	var t0 time.Time
	for {
		ag.vols.mu.Lock()
		st := ag.vols.state[id].state
		x, in := ag.vols.want[id]
		ag.vols.mu.Unlock()
		ag.bk.mu.Lock()
		ordered := ag.bk.ordered[run]
		ag.bk.mu.Unlock()
		var waited time.Duration
		if t0.IsZero() {
			t0 = time.Now()
		} else {
			waited = time.Since(t0)
		}
		if st != "" || !in || x.State != "active" || !ordered || waited >= backupHold {
			return st, waited
		}
		time.Sleep(200 * time.Millisecond)
	}
}

// backupRun runs one ordered backup and records its end for the next report. An order for a
// volume the agent is still making waits for it (volMade); the run is reported running meanwhile.
func (ag *Agent) backupRun(x nodeproto.Volume, o nodeproto.BackupOrder, e *runEntry) {
	done := func(r nodeproto.BackupRun) {
		ag.bk.mu.Lock()
		e.r, e.sent = r, false
		ag.bk.mu.Unlock()
		ag.poke()
	}
	j := BackupJob{Dir: ag.o.Dir, VG: ag.o.VolumeGroup, Volume: x.ID, Name: x.Name, Run: o.Run, Store: o.Store, Continues: o.Continues,
		KeyID: o.KeyID, Wait: true, Logf: ag.logf, Withdrawn: e.withdraw}
	if ag.o.VolumeGroup == "" {
		r := e.r
		r.State, r.Error = "failed", "this node has no volume group"
		done(r)
		return
	}
	st, held := ag.volMade(x.ID, o.Run)
	if held > 0 {
		how := "until the volume was made on this node"
		if st != "made" {
			how = "for the volume to be made on this node, and it is not"
		}
		ag.logf("backup run %s of %s: held %.1f s %s", o.Run, x.Name, held.Seconds(), how)
	}
	// Withdrawn before it began, as when the control plane finds the volume not made: nothing
	// was made or sent.
	if j.withdrawn() {
		while := "it had not begun"
		if held > 0 {
			while = "it waited for the volume to be made on this node"
		}
		r := e.r
		r.State, r.Error = "failed", withdrawnWords(while)
		os.MkdirAll(filepath.Dir(j.recordPath()), 0o700)
		writeRunRecord(j.recordPath(), r)
		ag.logf("backup run %s of %s: withdrawn and stopped while %s: its order left this node's set; nothing was made or sent, and the run is reported failed", o.Run, x.Name, while)
		done(r)
		return
	}
	if st != "made" {
		r := e.r
		r.State, r.Error = "failed", "the volume is not made on this node: nothing to back up"
		writeRunRecord(j.recordPath(), r)
		ag.logf("backup run %s of %s: failed: %s", o.Run, x.Name, r.Error)
		done(r)
		return
	}
	key, err := RepoKey(o.Repository.Key)
	if err != nil {
		r := e.r
		r.State, r.Error = "failed", err.Error()
		writeRunRecord(j.recordPath(), r)
		ag.logf("backup run %s of %s: failed: %s", o.Run, x.Name, r.Error)
		done(r)
		return
	}
	defer clear(key)
	j.Repo = restic.Repo{Address: o.Repository.Address, Username: o.Repository.Username, Password: o.Repository.Password, Key: key}
	if o.Repository.CAPEM != "" {
		// The target's authority is not secret; restic reads it from a file.
		ca := filepath.Join(ag.o.Dir, "backup-ca", o.Run.String()+".pem")
		os.MkdirAll(filepath.Dir(ca), 0o700)
		if err := state.WriteFile(ca, []byte(o.Repository.CAPEM), 0o600); err == nil {
			j.Repo.CACert = ca
			defer os.Remove(ca)
		}
	}
	done(RunBackup(j))
}

// backupReports is every run the agent holds, for the report, sorted by run.
func (ag *Agent) backupReports() []nodeproto.BackupRun {
	if ag.bk == nil {
		return nil
	}
	ag.bk.mu.Lock()
	defer ag.bk.mu.Unlock()
	var out []nodeproto.BackupRun
	for _, e := range ag.bk.runs {
		out = append(out, e.r)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Run.String() < out[j].Run.String() })
	return out
}

// backupSent marks the runs a report carried, as they were.
func (ag *Agent) backupSent(rs []nodeproto.BackupRun) {
	if ag.bk == nil {
		return
	}
	ag.bk.mu.Lock()
	defer ag.bk.mu.Unlock()
	for _, r := range rs {
		if e := ag.bk.runs[r.Run]; e != nil && e.r == r {
			e.sent = true
		}
	}
}

func backupSig(rs []nodeproto.BackupRun) string {
	b, _ := json.Marshal(rs)
	return string(b)
}
