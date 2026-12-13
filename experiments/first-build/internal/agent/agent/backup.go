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

	// Set is the backup set the run is part of (protocol 17), as its order names it: the run is
	// one of RunSet's volumes, its backup is tagged set=SET, and its record is
	// DIR/backup-runs/RUN-VOLUME.json, since a set's run has several volumes. "" for a run alone.
	Set string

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
	return filepath.Join(j.Dir, d, recordName(j.Run, j.Volume, j.Set != ""))
}

// recordName is a run's record's file name: RUN.json for a run alone and a restore, and
// RUN-VOLUME.json for each volume of a set's run.
func recordName(run, vol ident.ID, set bool) string {
	if set {
		return run.String() + "-" + vol.String() + ".json"
	}
	return run.String() + ".json"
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
	p := newPart(&j)
	if err := os.MkdirAll(filepath.Dir(j.recordPath()), 0o700); err != nil {
		return p.fail("making the run's record: %v", err)
	}
	lk, err := lockBackups(j.Dir, j.Wait)
	if err != nil {
		return p.fail("%v", err)
	}
	defer lk.Close()
	cleanBackupsLocked(j.Dir, j.VG, j.Logf)
	if err := writeRunRecord(j.recordPath(), p.r); err != nil {
		return p.fail("recording the run: %v", err)
	}
	if j.withdrawn() {
		return p.stopped()
	}
	j.logf("backup run %s of %s: started", j.Run, j.Name)
	tool, err := restic.Find(j.Restic)
	if err != nil {
		return p.fail("%v", err)
	}
	lvm := volume.LVM{VG: j.VG}
	id := j.Volume.String()
	p.while = "it made the snapshot"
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
			return p.stopped()
		}
		return p.fail("%v", err)
	}
	p.snapped(lvm)
	defer p.release()
	return p.send(tool, at, dev)
}

// part is one volume's part of a run: its report, how far it went, and its snapshot once made.
// A run alone has one; a set's run has one for each volume (RunSet).
type part struct {
	j     *BackupJob
	r     nodeproto.BackupRun
	t0    time.Time
	while string // how far the run went, for a withdrawn run's line
	mnt   string // the snapshot's mount, once the snapshot is made
	// release unmounts and removes the snapshot, once, and says whether it filled; nil before
	// the snapshot is made.
	release func() error
}

func newPart(j *BackupJob) *part {
	r := nodeproto.BackupRun{Volume: j.Volume, Run: j.Run, Order: "backup", State: "running", Store: j.Store}
	if j.Set != "" {
		s := j.Set
		r.Set = &s
	}
	return &part{j: j, r: r, t0: time.Now(), while: "it waited for the node's backup lock"}
}

func (p *part) fail(format string, a ...any) nodeproto.BackupRun {
	p.r.State, p.r.Error = "failed", fmt.Sprintf(format, a...)
	p.j.logf("backup run %s of %s: failed: %s", p.j.Run, p.j.Name, p.r.Error)
	writeRunRecord(p.j.recordPath(), p.r)
	return p.r
}

// stopped ends a run whose order was withdrawn, where it is (BackupJob.Withdrawn): a process
// still working in the snapshot is ended, the snapshot is unmounted and removed as a failed
// run's is, and one line says how far the run was.
func (p *part) stopped() nodeproto.BackupRun {
	j := p.j
	left := "nothing of it is left on the node"
	if p.mnt != "" {
		killUnder(p.mnt)
	}
	if p.release != nil {
		if err := p.release(); err != nil {
			left = "cleaning up: " + err.Error()
		} else {
			left = "its snapshot is unmounted and removed"
		}
	}
	p.r.State, p.r.Error = "failed", withdrawnWords(p.while)
	writeRunRecord(j.recordPath(), p.r)
	j.logf("backup run %s of %s: withdrawn and stopped while %s, %.1f s after it began: its order left this node's set; restic named no backup, the run is reported failed, and %s",
		j.Run, j.Name, p.while, time.Since(p.t0).Seconds(), left)
	return p.r
}

// snapped records that the volume's snapshot is made: from here every way out removes it.
func (p *part) snapped(lvm volume.LVM) {
	j, id := p.j, p.j.Volume.String()
	p.mnt = BackupMount(j.Name, j.Volume)
	released := false
	p.release = func() error {
		if released {
			return nil
		}
		released = true
		uerr := volume.Unmount(p.mnt)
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
}

// send backs up the snapshot at dev with the time at: it mounts it read-only, runs restic over
// its data directory, asks the target for the backup on a new connection, and removes the
// snapshot. The snapshot must be made (snapped).
func (p *part) send(tool *restic.Tool, at time.Time, dev string) nodeproto.BackupRun {
	j := p.j
	p.while = "it mounted the snapshot"
	if err := volume.MountRO(dev, p.mnt); err != nil {
		if j.withdrawn() {
			return p.stopped()
		}
		return p.fail("%v", err)
	}
	data := filepath.Join(p.mnt, volume.DataDir)
	if fi, err := os.Lstat(data); err != nil || !fi.IsDir() {
		return p.fail("the volume holds no data directory: nothing to back up")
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
		return p.stopped()
	}
	repo := j.Repo
	if repo.CacheDir == "" {
		repo.CacheDir = filepath.Join(j.Dir, "restic-cache")
	}
	c := &restic.Client{Tool: tool, Repo: repo}
	p.while = "it opened the volume's repository at the target"
	made, err := c.Ensure(sctx)
	if err != nil {
		if j.withdrawn() {
			return p.stopped()
		}
		return p.fail("%v", err)
	}
	if made {
		j.logf("backup run %s of %s: made the volume's repository at the target", j.Run, j.Name)
	}
	if err := c.Unlock(sctx); err != nil {
		if j.withdrawn() {
			return p.stopped()
		}
		return p.fail("%v", err)
	}
	// One writer (L6): when the newest backup at the repository was written by another store,
	// one this store does not carry on from, nothing is sent. The report names that store, its
	// backup and when it was taken, and the control plane opens [other-writer] on it.
	if !made {
		p.while = "it read the target's backups before the run"
		ss, err := c.Snapshots(sctx)
		if err != nil {
			if j.withdrawn() {
				return p.stopped()
			}
			return p.fail("listing the target's backups before the run: %v", err)
		}
		if n, other := otherWriter(ss, j.Store, j.Continues); other {
			ns, at := tagValue(n.Tags, "store"), n.Time.UTC().Format(time.RFC3339Nano)
			p.r.Store, p.r.Backup, p.r.TakenAt = ns, n.ID, at
			return p.fail("the newest backup of %s at the target was written by store %s at %s, and this store does not carry on from it; nothing was sent", j.Name, ns, at)
		}
	}
	store := j.Store
	if store == "" {
		store = "none"
	}
	tags := []string{"store=" + store, "key=" + j.KeyID, "volume=" + j.Name}
	if j.Set != "" {
		tags = append(tags, "set="+j.Set) // one set, one time (plans/release-13.md, decision 7)
	}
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
		name := j.Run.String()
		if j.Set != "" {
			name += "-" + j.Volume.String() // a set's run has several volumes
		}
		src, empty = filepath.Join(j.Dir, "backup-empty", name), true
		if err := os.MkdirAll(src, 0o700); err != nil {
			return p.fail("making the empty volume's marker: %v", err)
		}
		defer os.RemoveAll(src)
		if err := os.WriteFile(filepath.Join(src, EmptyMarker), nil, 0o600); err != nil {
			return p.fail("making the empty volume's marker: %v", err)
		}
		tags = append(tags, "empty=1")
	}
	p.while = "restic sent the volume's data to the target"
	if j.withdrawn() {
		return p.stopped()
	}
	sum, err := c.BackupAt(sctx, src, tags, at)
	if err != nil {
		if j.withdrawn() {
			return p.stopped()
		}
		return p.fail("%v", err)
	}
	// From here the backup is at the target, which is append-only: a withdrawal now is too late,
	// and the run ends as ordered. The control plane does not take its report.
	if j.withdrawn() {
		j.logf("backup run %s of %s: withdrawn after restic named backup %s, %.1f s after it began: the backup stays at the target, and the run ends as ordered",
			j.Run, j.Name, short(sum.ID), time.Since(p.t0).Seconds())
	}
	if err := p.release(); err != nil {
		return p.fail("%v", err)
	}
	// Good: the target lists it, asked again on a new connection (a new restic process).
	ss, err := c.Snapshots(ctx)
	if err != nil {
		return p.fail("the backup %s was sent, and listing the target's backups then failed: %v", short(sum.ID), err)
	}
	var got *restic.Snapshot
	for i := range ss {
		if ss[i].ID == sum.ID {
			got = &ss[i]
		}
	}
	if got == nil {
		return p.fail("the backup %s was sent, and the target does not list it", short(sum.ID))
	}
	if !got.Time.Equal(at) {
		// A restic that did not take the time it was given: the store records the instant the
		// data is from all the same, and the line says the target lists another.
		j.logf("backup run %s of %s: the target lists backup %s at %s, not at %s, the instant before its snapshot, which is the time recorded",
			j.Run, j.Name, short(sum.ID), got.Time.UTC().Format(time.RFC3339Nano), at.Format(time.RFC3339Nano))
	}
	p.r.State, p.r.Backup, p.r.TakenAt, p.r.SizeBytes, p.r.Listed = "done", sum.ID, at.Format(time.RFC3339Nano), sum.BytesAdded, int64(len(ss))
	writeRunRecord(j.recordPath(), p.r)
	if empty {
		j.logf("backup run %s of %s: done: backup %s records the volume empty: its data directory held nothing, and one empty marker file was sent in its place; %d backups listed at the target, %.1f s (restic %s)",
			j.Run, j.Name, short(sum.ID), len(ss), time.Since(p.t0).Seconds(), tool.Version)
		return p.r
	}
	j.logf("backup run %s of %s: done: backup %s, %d bytes added of %d read, %d backups listed at the target, %.1f s (restic %s)",
		j.Run, j.Name, short(sum.ID), sum.BytesAdded, sum.BytesProcessed, len(ss), time.Since(p.t0).Seconds(), tool.Version)
	return p.r
}

// ---- a backup set's run: the snapshots of its volumes at one instant ----

// freezeBound is the longest a set's volumes stay frozen: a watchdog thaws every one of them
// this long after the first freeze, whatever the run is doing (plans/release-13.md, decision 3).
// The freeze took 0.25 to 0.5 s for two volumes and 0.6 to 0.7 s for four on the documented
// machine (experiments/x7-frozen-snapshot, runs 2 and 3).
const freezeBound = 10 * time.Second

// RunSet runs one backup set's run on this node (plans/release-13.md, decisions 2 and 3, slice
// T2): the backups of its volumes at one instant. js are the set's volumes, each a job with the
// run's Dir, VG, Run, Set, Store, Restic, Timeout, Wait and Logf; it returns one report for each,
// in js's order. It never returns an error: a failure is a report's state and line.
//
// In order: the run's records and the node's backup lock, as a run alone takes them; the stated
// time, read before anything else is done to a volume, so it is never later than the data; the
// room for every volume's snapshot, read once from the group (volume.LVM.SetRoom), where a
// volume without room fails with the room's words, is frozen by no one, and the others go on;
// then each remaining volume's filesystem is frozen, each snapshot is taken with lvcreate and
// nothing else, and every volume is thawed (freezeAndSnap). Only then are the snapshots' devices
// waited for, mounted and sent, one volume after another, as a run alone sends one. A volume
// whose order is withdrawn is stopped where it is, as a run alone is; the others go on.
//
// One volume left after the room check has its snapshot taken with no freeze: a snapshot is one
// instant by itself. A freeze or snapshot that fails while the set is frozen fails the whole
// set's run: every volume is thawed, the snapshots this run made are removed, and every volume's
// report names the volume that failed (new: for the owner to overturn).
func RunSet(js []BackupJob) []nodeproto.BackupRun {
	ps := make([]*part, len(js))
	out := make([]nodeproto.BackupRun, len(js))
	ended := make([]bool, len(js))
	for i := range js {
		ps[i] = newPart(&js[i])
	}
	// order is js's indexes by volume identity: the order of the freezes, the snapshots and the
	// sends.
	order := make([]int, len(js))
	for i := range order {
		order[i] = i
	}
	sort.Slice(order, func(a, b int) bool { return js[order[a]].Volume.String() < js[order[b]].Volume.String() })
	end := func(i int, r nodeproto.BackupRun) { out[i], ended[i] = r, true }
	failRest := func(format string, a ...any) []nodeproto.BackupRun {
		for _, i := range order {
			if !ended[i] {
				end(i, ps[i].fail(format, a...))
			}
		}
		return out
	}
	if len(js) == 0 {
		return out
	}
	j0 := &js[0]
	if err := os.MkdirAll(filepath.Dir(j0.recordPath()), 0o700); err != nil {
		return failRest("making the run's record: %v", err)
	}
	lk, err := lockBackups(j0.Dir, j0.Wait)
	if err != nil {
		return failRest("%v", err)
	}
	defer lk.Close()
	cleanBackupsLocked(j0.Dir, j0.VG, j0.Logf)
	var names []string
	for _, i := range order {
		if err := writeRunRecord(js[i].recordPath(), ps[i].r); err != nil {
			end(i, ps[i].fail("recording the run: %v", err))
			continue
		}
		if js[i].withdrawn() {
			end(i, ps[i].stopped())
			continue
		}
		names = append(names, js[i].Name)
	}
	if len(names) == 0 {
		return out
	}
	j0.logf("backup run %s of set %s: started: %d volumes, %s", j0.Run, j0.Set, len(names), strings.Join(names, ", "))
	tool, err := restic.Find(j0.Restic)
	if err != nil {
		return failRest("%v", err)
	}
	lvm := volume.LVM{VG: j0.VG}
	for _, i := range order {
		ps[i].while = "it made the snapshots of the set"
	}
	// The stated time, before the room check and the first freeze: never later than the data.
	at := time.Now().UTC()
	var ids []string
	for _, i := range order {
		if !ended[i] {
			ids = append(ids, js[i].Volume.String())
		}
	}
	need, refused, err := lvm.SetRoom(ids)
	if err != nil {
		return failRest("%v", err)
	}
	var vs []setVol
	var idx []int // vs's indexes into js
	for _, i := range order {
		if ended[i] {
			continue
		}
		id := js[i].Volume.String()
		if e, ok := refused[id]; ok {
			end(i, ps[i].fail("%v", e))
			continue
		}
		vs = append(vs, setVol{id: id, name: js[i].Name, dir: filepath.Join(js[i].Dir, "volumes", id), dev: lvm.Dev(id), need: need[id]})
		idx = append(idx, i)
	}
	if len(vs) == 0 {
		return out
	}
	taken, words, err := freezeAndSnap(lvm, vs, at, j0)
	for k, i := range idx {
		if taken[k] {
			ps[i].snapped(lvm)
			defer ps[i].release()
		}
	}
	if err != nil {
		// Every volume is thawed and no snapshot of the set is left (freezeAndSnap).
		for _, i := range idx {
			end(i, ps[i].fail("%v", err))
		}
		return out
	}
	j0.logf("backup run %s of set %s: %s", j0.Run, j0.Set, words)
	// After the thaw: each snapshot's device, then the sends, one volume after another. A volume
	// waits with its snapshot standing while those before it are sent.
	for _, i := range idx {
		ps[i].while = "it waited, its snapshot made, for its turn among the set's volumes"
	}
	for k, i := range idx {
		p := ps[i]
		if js[i].withdrawn() {
			end(i, p.stopped())
			continue
		}
		p.while = "it waited for the snapshot's device"
		dev, err := lvm.SnapshotWait(vs[k].id)
		if err != nil {
			if js[i].withdrawn() {
				end(i, p.stopped())
			} else {
				end(i, p.fail("%v", err))
			}
			p.release()
			continue
		}
		end(i, p.send(tool, at, dev))
		p.release()
	}
	return out
}

// setVol is one volume of a set's instant: its identity, label, mount, device, and the room its
// snapshot takes.
type setVol struct {
	id, name, dir, dev string
	need               int64
}

// frozen is the set of filesystems a set's run has frozen, thawed once, by the run or by its
// watchdog, whichever comes first.
type frozen struct {
	mu     sync.Mutex
	dirs   []string
	thawed bool // the thaw has run: a filesystem frozen after it is thawed at once
	fired  bool // the watchdog ran the thaw
	errs   []string
}

// add records a filesystem the run froze; after the thaw has run it is thawed at once.
func (f *frozen) add(dir string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.thawed {
		f.thawOne(dir)
		return
	}
	f.dirs = append(f.dirs, dir)
}

// thaw thaws every filesystem added, once. It holds the lock while it thaws, so the run waits for
// a watchdog's thaw in progress.
func (f *frozen) thaw(byWatchdog bool) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.thawed {
		return
	}
	f.thawed, f.fired = true, byWatchdog
	for _, d := range f.dirs {
		f.thawOne(d)
	}
}

// thawOne thaws one filesystem, trying three times; under the lock.
func (f *frozen) thawOne(dir string) {
	var err error
	for try := 0; try < 3; try++ {
		if _, err = volume.Thaw(dir); err == nil {
			return
		}
		time.Sleep(100 * time.Millisecond)
	}
	f.errs = append(f.errs, err.Error())
}

// freezeAndSnap takes the snapshots of vs at one instant: it freezes each volume's filesystem,
// takes each snapshot, and thaws them all (plans/release-13.md, decision 2). A watchdog thaws
// every volume freezeBound after the first freeze, whatever the run is doing, and every way out
// of this function thaws them too. It returns which snapshots were taken and the line that says
// how long the volumes were frozen. On an error every volume is thawed and the snapshots it made
// are removed, so none is taken; the error names the volume, says how long the set was frozen,
// and is the whole set's report.
//
// A volume not mounted at its directory is not frozen: nothing writes to it there. Its snapshot
// is taken with the others'. With one volume nothing is frozen: its snapshot is one instant by
// itself.
func freezeAndSnap(lvm volume.LVM, vs []setVol, at time.Time, j *BackupJob) (taken []bool, words string, err error) {
	taken = make([]bool, len(vs))
	stated := at.Format(time.RFC3339Nano)
	if len(vs) == 1 {
		if err := lvm.TakeSnapshot(vs[0].id, vs[0].need); err != nil {
			return taken, "", err
		}
		taken[0] = true
		return taken, fmt.Sprintf("nothing was frozen: one volume of the set, %s, had room for its snapshot, and one snapshot is one instant by itself; the stated time %s, read before it", vs[0].name, stated), nil
	}
	fz := &frozen{}
	t0 := time.Now()
	wd := time.AfterFunc(freezeBound, func() {
		fz.thaw(true)
		j.logf("backup run %s of set %s: the watchdog thawed every volume of the set, %.1f s after the first freeze", j.Run, j.Set, time.Since(t0).Seconds())
	})
	defer func() {
		wd.Stop()
		fz.thaw(false) // every way out
	}()
	// undo ends a failed instant: every volume thawed, then this run's snapshots removed.
	undo := func(what string, cause error) ([]bool, string, error) {
		wd.Stop()
		fz.thaw(false)
		ms := time.Since(t0).Milliseconds()
		for k := range vs {
			if taken[k] {
				lvm.RemoveSnapshot(vs[k].id)
				taken[k] = false
			}
		}
		thawed := fmt.Sprintf("every volume was thawed after %d ms", ms)
		if len(fz.errs) > 0 {
			thawed = "the thaw failed: " + strings.Join(fz.errs, "; ")
		}
		return taken, "", fmt.Errorf("the set's backup failed: %s while the set was frozen (%v); %s; no snapshot of the set was kept", what, cause, thawed)
	}
	var skipped []string
	for _, v := range vs {
		if err := volume.Freeze(v.dir, v.dev); err != nil {
			if errors.Is(err, volume.ErrNotMounted) {
				skipped = append(skipped, v.name)
				continue
			}
			return undo("the filesystem of volume "+v.name+" could not be frozen", err)
		}
		fz.add(v.dir)
	}
	t1 := time.Now()
	for k, v := range vs {
		if err := lvm.TakeSnapshot(v.id, v.need); err != nil {
			return undo("the snapshot of volume "+v.name+" could not be taken", err)
		}
		taken[k] = true
	}
	t2 := time.Now()
	held := freezeHold()
	if held > 0 {
		j.logf("backup run %s of set %s: test hook: the freeze is held %d ms after the snapshots, before the thaw", j.Run, j.Set, held.Milliseconds())
		time.Sleep(held)
	}
	t3 := time.Now()
	wd.Stop()
	fz.thaw(false)
	t4 := time.Now()
	fz.mu.Lock()
	fired, errs := fz.fired, fz.errs
	fz.mu.Unlock()
	if fired {
		return undo("the freeze outlasted its bound of "+freezeBound.String()+", and the watchdog thawed every volume", errors.New("the snapshots may not be of one instant"))
	}
	if len(errs) > 0 {
		return undo("the thaw failed", errors.New(strings.Join(errs, "; ")))
	}
	n := len(vs) - len(skipped)
	words = fmt.Sprintf("%d volumes frozen for %d ms, and their snapshots taken at one instant (freezes %d ms, snapshots %d ms, thaws %d ms); the stated time %s, read before the first freeze",
		n, t4.Sub(t0).Milliseconds(), t1.Sub(t0).Milliseconds(), t2.Sub(t1).Milliseconds(), t4.Sub(t3).Milliseconds(), stated)
	if held > 0 {
		words += fmt.Sprintf("; the test hook held the freeze %d ms of it", t3.Sub(t2).Milliseconds())
	}
	if len(skipped) > 0 {
		words += fmt.Sprintf("; not frozen, since no filesystem of theirs is mounted on this node: %s", strings.Join(skipped, ", "))
	}
	return taken, words, nil
}

// freezeHold is a test hook (plans/release-13.md, slice T2, Tn.3): with NEXTGEN_TEST_HOOKS=1 and
// NEXTGEN_TEST_FREEZE_HOLD naming a file, a set's run that finds the file when its snapshots are
// taken reads a number of milliseconds from it, removes it, and holds the freeze that long
// before the thaw, once. A script kills the agent then, or lets the watchdog thaw.
func freezeHold() time.Duration {
	if os.Getenv("NEXTGEN_TEST_HOOKS") != "1" {
		return 0
	}
	f := os.Getenv("NEXTGEN_TEST_FREEZE_HOLD")
	if f == "" {
		return 0
	}
	b, err := os.ReadFile(f)
	if err != nil {
		return 0
	}
	os.Remove(f)
	ms, err := strconv.Atoi(strings.TrimSpace(string(b)))
	if err != nil || ms <= 0 {
		return 0
	}
	return time.Duration(ms) * time.Millisecond
}

// thawAtStart thaws every volume the agent holds mounted, at its start, before anything else
// touches them (plans/release-13.md, decision 3): a freeze outlives the process that took it, so
// an agent killed while a set's volumes were frozen left them frozen, and every write to them
// waits until this thaw (experiments/x7-frozen-snapshot, run 4). A volume that was not frozen
// says nothing. The agent's unit thaws the same volumes when it stops for any reason
// (ExecStopPost in scripts/home-trial/nextgen-agent.service).
func thawAtStart(dir string, logf func(string, ...any)) {
	thawed, errs := volume.ThawUnder(filepath.Join(dir, "volumes"))
	for _, d := range thawed {
		logf("backup: the volume at %s was frozen at the agent's start, as a set's run cut during its freeze leaves it; it is thawed", d)
	}
	for _, err := range errs {
		logf("backup: at the agent's start, a thaw: %v", err)
	}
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

// readRunRecords reads the run records in dir, by file name: RUN.json for a run alone or a
// restore, RUN-VOLUME.json for each volume of a set's run.
func readRunRecords(dir string) map[string]nodeproto.BackupRun {
	out := map[string]nodeproto.BackupRun{}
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
		out[e.Name()] = r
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
		for name, r := range readRunRecords(filepath.Join(dir, d)) {
			if r.State != "running" {
				continue
			}
			r.State, r.Error = "failed", cutWords
			if r.Order == "restore" {
				r.Error = restoreCutWords
			}
			if err := writeRunRecord(filepath.Join(dir, d, name), r); err != nil {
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

// backups is the agent's ordered runs, by run. A set's run is one entry whose parts are its
// volumes (protocol 17): a node's runs are keyed by run and volume.
type backups struct {
	mu      sync.Mutex
	runs    map[ident.ID]*runEntry
	ordered map[ident.ID]bool // the runs the last Assign orders
	parts   map[partKey]bool  // the volumes of a set's run the last Assign orders
}

// partKey is one volume of a set's run.
type partKey struct{ run, vol ident.ID }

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
	// parts are the volumes of a set's run, by volume, each with its own report, withdrawal and
	// record; r, sent and withdraw are then unused. Nil for a run alone and a restore.
	parts map[ident.ID]*runEntry
}

// backupStart thaws every volume the agent holds, cleans what a cut run left and loads the
// records of ordered runs, before the first report. It runs once, at the agent's start.
func (ag *Agent) backupStart() {
	ag.bk = &backups{runs: map[ident.ID]*runEntry{}}
	thawAtStart(ag.o.Dir, ag.logf)
	CleanBackups(ag.o.Dir, ag.o.VolumeGroup, ag.logf)
	for _, r := range readRunRecords(filepath.Join(ag.o.Dir, runsDir)) {
		if r.Set == nil {
			ag.bk.runs[r.Run] = &runEntry{r: r}
			continue
		}
		e := ag.bk.runs[r.Run]
		if e == nil || e.parts == nil {
			e = &runEntry{parts: map[ident.ID]*runEntry{}}
			ag.bk.runs[r.Run] = e
		}
		e.parts[r.Volume] = &runEntry{r: r}
	}
}

// backupAssign takes the Assign's volumes: a backup order not yet known starts a run; a run still
// running whose order the set no longer carries is withdrawn, and is stopped where it is; a run
// that has ended, has been reported, and is no longer ordered is let go, with its record. The
// set is every order the control plane holds for the node: an order is withdrawn only by its
// absence.
//
// Orders that carry one Set and one Run are one set's run (protocol 17): it starts once, with
// every volume the Assign orders in it, and each volume is withdrawn by its own order's absence.
// A volume ordered in a set's run that has already begun is reported failed: the run's instant
// is past.
func (ag *Agent) backupAssign(vols []nodeproto.Volume) {
	ordered := map[ident.ID]bool{}
	parts := map[partKey]bool{}
	sets := map[ident.ID][]nodeproto.Volume{} // the set runs this Assign starts
	var setRuns []ident.ID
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
		if o.Set != nil {
			parts[partKey{o.Run, x.ID}] = true
			e, known := ag.bk.runs[o.Run]
			if !known {
				if sets[o.Run] == nil {
					setRuns = append(setRuns, o.Run)
				}
				sets[o.Run] = append(sets[o.Run], x)
				continue
			}
			if e.parts != nil && e.parts[x.ID] == nil {
				s := *o.Set
				r := nodeproto.BackupRun{Volume: x.ID, Run: o.Run, Order: "backup", State: "failed", Store: o.Store, Set: &s,
					Error: "the set's run had begun without this volume, and its instant is past: it is backed up at the set's next run"}
				e.parts[x.ID] = &runEntry{r: r}
				ag.logf("backup run %s of %s: failed: %s", o.Run, x.Name, r.Error)
			}
			continue
		}
		if _, ok := ag.bk.runs[o.Run]; ok {
			continue
		}
		e := &runEntry{r: nodeproto.BackupRun{Volume: x.ID, Run: o.Run, Order: "backup", State: "running", Store: o.Store}, withdraw: make(chan struct{})}
		ag.bk.runs[o.Run] = e
		go ag.backupRun(x, *o, e)
	}
	for _, run := range setRuns {
		xs := sets[run]
		e := &runEntry{parts: map[ident.ID]*runEntry{}}
		for _, x := range xs {
			s := *x.Backup.Set
			e.parts[x.ID] = &runEntry{r: nodeproto.BackupRun{Volume: x.ID, Run: run, Order: "backup", State: "running", Store: x.Backup.Store, Set: &s},
				withdraw: make(chan struct{})}
		}
		ag.bk.runs[run] = e
		go ag.backupSetRun(xs, e)
	}
	for id, e := range ag.bk.runs {
		if e.parts != nil {
			over := !ordered[id]
			for vid, p := range e.parts {
				if !parts[partKey{id, vid}] && p.r.State == "running" && p.withdraw != nil && !p.gone {
					p.gone = true
					close(p.withdraw)
				}
				if p.r.State == "running" || !p.sent {
					over = false
				}
			}
			if over {
				delete(ag.bk.runs, id)
				for vid := range e.parts {
					os.Remove(filepath.Join(ag.o.Dir, runsDir, recordName(id, vid, true)))
				}
			}
			continue
		}
		if !ordered[id] && e.r.State == "running" && e.withdraw != nil && !e.gone {
			e.gone = true
			close(e.withdraw)
		}
		if !ordered[id] && e.r.State != "running" && e.sent {
			delete(ag.bk.runs, id)
			os.Remove(filepath.Join(ag.o.Dir, runsDir, id.String()+".json"))
		}
	}
	ag.bk.ordered, ag.bk.parts = ordered, parts
}

// volMade waits while the volume id is in the node's Assign, active, and neither made, missing
// nor aside on this node yet, and while its run is still ordered (still), for at most backupHold.
// It returns the volume's state then, and how long it waited (0 when it did not).
func (ag *Agent) volMade(id ident.ID, still func() bool) (string, time.Duration) {
	var t0 time.Time
	for {
		ag.vols.mu.Lock()
		st := ag.vols.state[id].state
		x, in := ag.vols.want[id]
		ag.vols.mu.Unlock()
		ordered := still()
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
	still := func() bool {
		ag.bk.mu.Lock()
		defer ag.bk.mu.Unlock()
		return ag.bk.ordered[o.Run]
	}
	j, failed, cleanup := ag.backupJob(x, o, "", e.r, e.withdraw, still)
	defer cleanup()
	if failed != nil {
		done(*failed)
		return
	}
	done(RunBackup(j))
}

// backupSetRun runs one set's run (RunSet) and records each volume's end for the next report.
// It waits first for each volume to be made, as a run alone does.
func (ag *Agent) backupSetRun(xs []nodeproto.Volume, e *runEntry) {
	run, set := xs[0].Backup.Run, *xs[0].Backup.Set
	done := func(vol ident.ID, r nodeproto.BackupRun) {
		ag.bk.mu.Lock()
		p := e.parts[vol]
		p.r, p.sent = r, false
		ag.bk.mu.Unlock()
		ag.poke()
	}
	var js []BackupJob
	for _, x := range xs {
		ag.bk.mu.Lock()
		p := e.parts[x.ID]
		r0, withdraw := p.r, p.withdraw
		ag.bk.mu.Unlock()
		k := partKey{run, x.ID}
		still := func() bool {
			ag.bk.mu.Lock()
			defer ag.bk.mu.Unlock()
			return ag.bk.parts[k]
		}
		j, failed, cleanup := ag.backupJob(x, *x.Backup, set, r0, withdraw, still)
		defer cleanup()
		if failed != nil {
			done(x.ID, *failed)
			continue
		}
		js = append(js, j)
	}
	if len(js) == 0 {
		return
	}
	for i, r := range RunSet(js) {
		done(js[i].Volume, r)
	}
}

// backupJob makes the job of one ordered volume: it waits for the volume to be made on this node
// (volMade) while still says its order stands, and reads the order's repository. It returns the
// job, or the failed report of a run that cannot begin; cleanup clears the key and removes the
// authority's file once the run is over.
func (ag *Agent) backupJob(x nodeproto.Volume, o nodeproto.BackupOrder, set string, r0 nodeproto.BackupRun,
	withdraw chan struct{}, still func() bool) (BackupJob, *nodeproto.BackupRun, func()) {
	var undo []func()
	cleanup := func() {
		for _, f := range undo {
			f()
		}
	}
	j := BackupJob{Dir: ag.o.Dir, VG: ag.o.VolumeGroup, Volume: x.ID, Name: x.Name, Run: o.Run, Store: o.Store, Continues: o.Continues,
		KeyID: o.KeyID, Wait: true, Logf: ag.logf, Withdrawn: withdraw, Set: set}
	failed := func(words string) (BackupJob, *nodeproto.BackupRun, func()) {
		r := r0
		r.State, r.Error = "failed", words
		return j, &r, cleanup
	}
	if ag.o.VolumeGroup == "" {
		return failed("this node has no volume group")
	}
	st, held := ag.volMade(x.ID, still)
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
		j2, r, c := failed(withdrawnWords(while))
		os.MkdirAll(filepath.Dir(j.recordPath()), 0o700)
		writeRunRecord(j.recordPath(), *r)
		ag.logf("backup run %s of %s: withdrawn and stopped while %s: its order left this node's set; nothing was made or sent, and the run is reported failed", o.Run, x.Name, while)
		return j2, r, c
	}
	if st != "made" {
		j2, r, c := failed("the volume is not made on this node: nothing to back up")
		writeRunRecord(j.recordPath(), *r)
		ag.logf("backup run %s of %s: failed: %s", o.Run, x.Name, r.Error)
		return j2, r, c
	}
	key, err := RepoKey(o.Repository.Key)
	if err != nil {
		j2, r, c := failed(err.Error())
		writeRunRecord(j.recordPath(), *r)
		ag.logf("backup run %s of %s: failed: %s", o.Run, x.Name, r.Error)
		return j2, r, c
	}
	undo = append(undo, func() { clear(key) })
	j.Repo = restic.Repo{Address: o.Repository.Address, Username: o.Repository.Username, Password: o.Repository.Password, Key: key}
	if o.Repository.CAPEM != "" {
		// The target's authority is not secret; restic reads it from a file.
		name := o.Run.String() + ".pem"
		if set != "" {
			name = o.Run.String() + "-" + x.ID.String() + ".pem"
		}
		ca := filepath.Join(ag.o.Dir, "backup-ca", name)
		os.MkdirAll(filepath.Dir(ca), 0o700)
		if err := state.WriteFile(ca, []byte(o.Repository.CAPEM), 0o600); err == nil {
			j.Repo.CACert = ca
			undo = append(undo, func() { os.Remove(ca) })
		}
	}
	return j, nil, cleanup
}

// backupReports is every run the agent holds, for the report, sorted by run and volume.
func (ag *Agent) backupReports() []nodeproto.BackupRun {
	if ag.bk == nil {
		return nil
	}
	ag.bk.mu.Lock()
	defer ag.bk.mu.Unlock()
	var out []nodeproto.BackupRun
	for _, e := range ag.bk.runs {
		if e.parts != nil {
			for _, p := range e.parts {
				out = append(out, p.r)
			}
			continue
		}
		out = append(out, e.r)
	}
	sort.Slice(out, func(i, j int) bool {
		if a, b := out[i].Run.String(), out[j].Run.String(); a != b {
			return a < b
		}
		return out[i].Volume.String() < out[j].Volume.String()
	})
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
		e := ag.bk.runs[r.Run]
		if e != nil && e.parts != nil {
			e = e.parts[r.Volume]
		}
		if e != nil && e.r == r {
			e.sent = true
		}
	}
}

func backupSig(rs []nodeproto.BackupRun) string {
	b, _ := json.Marshal(rs)
	return string(b)
}
