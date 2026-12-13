//go:build linux

package agent

// The node's half of a volume made from a backup (plans/lose-the-machine.md, L5). Told to make a
// new volume with a restore order, the agent:
//
//  1. refuses when a labelled logical volume of that name is on the node and claimed by no
//     volume of the Assign: no volume is made beside it, and it is not adopted either (the
//     candidate rule's sentence, plans/recoverable.md, decision 4);
//  2. asks the repository for its backups and picks the one named, or the newest: with none, or
//     with a key that does not open the repository, it makes nothing and says which;
//  3. makes the logical volume with a mark that says it is being restored (or, finding it so
//     marked after a cut, formats it afresh), formats and mounts it;
//  4. restores the backup into its data directory with restic's own check of every file it
//     wrote, gives the data directory the owner and mode the backup recorded, and syncs;
//  5. only then gives the logical volume its label and the backup's identifier, and takes the
//     mark away, in one change of LVM's metadata; and reports the volume made.
//
// Until step 5 the volume is not ready: an instance that attaches it waits for the restore, and
// one whose restore fails is not started, with the node's line (R0112). Nothing starts on an
// empty volume in place of a backup.
//
// `nextgen agent restore` runs one restore with the same code and needs no control plane.

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"golang.org/x/sys/unix"

	"github.com/oldsj/k8s-nextgen/internal/agent/state"
	"github.com/oldsj/k8s-nextgen/internal/agent/volume"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/restic"
)

const restoreCutWords = "the run was cut: the process running it stopped before it ended; the half-made volume is formatted again and the restore starts over at the next try"

// RestoreJob is one volume made from a backup.
type RestoreJob struct {
	Dir    string   // the agent's state directory: the run's record, the node's backup lock, restic's cache
	ByHand bool     // `nextgen agent restore`: the record goes to runsByHandDir
	VG     string   // the node's volume group
	Volume ident.ID // the volume's identity: its logical volume is ngv-ID
	Name   string   // the volume's name, "home/pg-data": its label once made
	Size   int64    // the logical volume's size in bytes
	Run    ident.ID
	Repo   restic.Repo // the volume's repository, the credential and the key
	Backup string      // the backup's identifier, or "newest"
	// Mount is where the new filesystem is mounted for the restore. It stays mounted there when
	// the run ends well, and is unmounted when it fails.
	Mount string
	// UID and GID own the data directory when the backup recorded no owner for it: the volume's
	// owner, as for a volume made empty. -1 leaves it to root.
	UID, GID int
	// Claimed and Attached are the candidate rule's: the identities of the Assign's volumes, and
	// of the volumes a running instance has.
	Claimed, Attached map[string]bool
	Restic            string // restic's path; "" for restic on PATH
	// RootKeyID is the root key's identifier the restore order names (RestoreOrder.key_id,
	// protocol 15), the one `nextgen backup key check` prints; "" when the order names none.
	RootKeyID string
	Timeout   time.Duration
	Logf      func(format string, args ...any)
}

func (j *RestoreJob) logf(format string, args ...any) {
	if j.Logf != nil {
		j.Logf(format, args...)
	}
}

func (j *RestoreJob) recordPath() string {
	d := runsDir
	if j.ByHand {
		d = runsByHandDir
	}
	return filepath.Join(j.Dir, d, j.Run.String()+".json")
}

// RunRestore makes one volume from a backup and returns its report. It never returns an error: a
// failure is the report's state and line, which hold no secret and nothing of the volume's
// contents. On "done" the volume is labelled, made, and mounted at j.Mount.
func RunRestore(j RestoreJob) nodeproto.BackupRun {
	r := nodeproto.BackupRun{Volume: j.Volume, Run: j.Run, Order: "restore", State: "running"}
	mounted := false
	fail := func(format string, a ...any) nodeproto.BackupRun {
		if mounted {
			volume.Unmount(j.Mount) // a half-made volume is mounted for nobody
		}
		r.State, r.Error = "failed", fmt.Sprintf(format, a...)
		j.logf("restore run %s of %s: failed: %s", j.Run, j.Name, r.Error)
		writeRunRecord(j.recordPath(), r)
		return r
	}
	if err := os.MkdirAll(filepath.Dir(j.recordPath()), 0o700); err != nil {
		return fail("making the run's record: %v", err)
	}
	lk, err := lockBackups(j.Dir, true)
	if err != nil {
		return fail("%v", err)
	}
	defer lk.Close()
	if err := writeRunRecord(j.recordPath(), r); err != nil {
		return fail("recording the run: %v", err)
	}
	t0 := time.Now()
	lvm := volume.LVM{VG: j.VG}
	id := j.Volume.String()
	m, err := lvm.Marks(id)
	if err != nil {
		return fail("%v", err)
	}
	if m.Exists && m.Restoring == "" {
		return fail("the logical volume %s/%s%s is there and is not being made from a backup; nothing is restored over it", j.VG, volume.Prefix, id)
	}
	if !m.Exists {
		// Never beside labelled data, and never adopted in place of the restore ordered.
		if _, err := lvm.Beside(volume.Want{ID: id, Name: j.Name, Size: j.Size}, j.Claimed, false, j.Attached); err != nil {
			return fail("not made from a backup: %v; a volume ordered made from a backup adopts nothing, even with leave: to keep this data, declare the volume without from_backup", err)
		}
	}
	tool, err := restic.Find(j.Restic)
	if err != nil {
		return fail("not made from a backup: %v", err)
	}
	timeout := j.Timeout
	if timeout <= 0 {
		timeout = 6 * time.Hour
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	repo := j.Repo
	if repo.CacheDir == "" {
		repo.CacheDir = filepath.Join(j.Dir, "restic-cache")
	}
	c := &restic.Client{Tool: tool, Repo: repo}
	ss, err := c.Snapshots(ctx)
	var re *restic.Error
	switch {
	case errors.As(err, &re) && re.Kind == restic.KindNoRepo:
		return fail("the target holds no backup of %s; nothing was made, and nothing starts empty", j.Name)
	case errors.As(err, &re) && re.Kind == restic.KindWrongKey && j.RootKeyID != "":
		// The order names the cluster's root key (protocol 15), so the line names it as
		// `nextgen backup key check` does, and a person can hold a copy of a key against it.
		return fail("the backups of %s do not open under this cluster's key (identifier %s), derived from the root key %s, as `nextgen backup key check` names the cluster's key: another key wrote them; nothing was made, and nothing starts empty",
			j.Name, backupKeyID(j.Repo.Key), j.RootKeyID)
	case errors.As(err, &re) && re.Kind == restic.KindWrongKey:
		return fail("the backups of %s do not open under this cluster's key (identifier %s); nothing was made, and nothing starts empty",
			j.Name, backupKeyID(j.Repo.Key))
	case err != nil:
		return fail("not made from a backup: %v", err)
	}
	snap, why := pickBackup(ss, j.Backup)
	if snap == nil {
		return fail("the target holds no backup %sof %s; nothing was made, and nothing starts empty", why, j.Name)
	}
	if !m.Exists {
		if _, err := lvm.CreateRestoring(id, j.Size, j.Run.String()); err != nil {
			return fail("%v", err)
		}
	} else {
		j.logf("restore run %s of %s: the logical volume %s/%s%s was left half made by run %s: its filesystem is made again and the restore starts over",
			j.Run, j.Name, j.VG, volume.Prefix, id, m.Restoring)
	}
	dev, err := lvm.FormatRestoring(id, j.Mount)
	if err != nil {
		return fail("%v", err)
	}
	if err := volume.MountRestoring(dev, j.Mount); err != nil {
		return fail("%v", err)
	}
	mounted = true
	j.logf("restore run %s of %s: restoring backup %s taken %s", j.Run, j.Name, short(snap.ID), snap.Time.UTC().Format(time.RFC3339))
	data := filepath.Join(j.Mount, volume.DataDir)
	t1 := time.Now()
	if tagValue(snap.Tags, "empty") == "1" {
		// The backup of an empty volume (backup.go): its marker is not restored.
		if err := os.Mkdir(data, 0o755); err != nil && !errors.Is(err, fs.ErrExist) {
			return fail("making the data directory of an empty volume: %v", err)
		}
	} else if err := c.Restore(ctx, snap.ID, data); err != nil {
		return fail("restoring backup %s of %s: %v", short(snap.ID), j.Name, err)
	}
	secs := time.Since(t1).Seconds()
	uid, gid, mode, ok := parseTop(snap.Tags)
	if !ok {
		uid, gid, mode = j.UID, j.GID, 0o755
	}
	if err := os.Lchown(data, uid, gid); err != nil {
		return fail("giving the data directory its owner: %v", err)
	}
	if err := os.Chmod(data, mode); err != nil {
		return fail("giving the data directory its mode: %v", err)
	}
	n, files := treeSize(data)
	if err := syncFS(data); err != nil {
		return fail("syncing the restored filesystem: %v", err)
	}
	fsid := volume.FSUUID(dev)
	if err := lvm.FinishRestore(id, j.Name, fsid, snap.ID); err != nil {
		return fail("%v", err)
	}
	r.State, r.Backup, r.TakenAt, r.SizeBytes, r.Listed, r.Store = "done", snap.ID, snap.Time.UTC().Format(time.RFC3339Nano), n, int64(len(ss)), tagValue(snap.Tags, "store")
	writeRunRecord(j.recordPath(), r)
	rate := 0.0
	if secs > 0 {
		rate = float64(n) / secs / (1 << 20)
	}
	j.logf("restore run %s of %s: done: made from backup %s taken %s by store %s; %d bytes in %d files restored and checked in %.1f s (%.1f MiB/s), %.1f s in all; labelled (restic %s)",
		j.Run, j.Name, short(snap.ID), r.TakenAt, r.Store, n, files, secs, rate, time.Since(t0).Seconds(), tool.Version)
	return r
}

// pickBackup is the backup named by want, "newest" or "" for the newest listed, else the one
// whose identifier is want or starts with it (at least 8 digits). why names what was looked
// for, for the line when there is none.
func pickBackup(ss []restic.Snapshot, want string) (*restic.Snapshot, string) {
	if want == "" || want == "newest" {
		var best *restic.Snapshot
		for i := range ss {
			if best == nil || ss[i].Time.After(best.Time) {
				best = &ss[i]
			}
		}
		return best, ""
	}
	if len(want) >= 8 {
		for i := range ss {
			if ss[i].ID == want || strings.HasPrefix(ss[i].ID, want) {
				return &ss[i], ""
			}
		}
	}
	return nil, fmt.Sprintf("%s (it lists %d) ", short(want), len(ss))
}

// topTag records the owner and mode of the directory a backup runs in, which restic does not
// keep: "top=UID:GID:MODE", the mode in octal.
func topTag(dir string) string {
	var st syscall.Stat_t
	if err := syscall.Lstat(dir, &st); err != nil {
		return ""
	}
	return fmt.Sprintf("top=%d:%d:%04o", st.Uid, st.Gid, st.Mode&0o7777)
}

func parseTop(tags []string) (uid, gid int, mode os.FileMode, ok bool) {
	f := strings.Split(tagValue(tags, "top"), ":")
	if len(f) != 3 {
		return 0, 0, 0, false
	}
	u, e1 := strconv.Atoi(f[0])
	g, e2 := strconv.Atoi(f[1])
	m, e3 := strconv.ParseUint(f[2], 8, 32)
	if e1 != nil || e2 != nil || e3 != nil || u < 0 || g < 0 {
		return 0, 0, 0, false
	}
	mode = os.FileMode(m & 0o777)
	if m&0o4000 != 0 {
		mode |= os.ModeSetuid
	}
	if m&0o2000 != 0 {
		mode |= os.ModeSetgid
	}
	if m&0o1000 != 0 {
		mode |= os.ModeSticky
	}
	return u, g, mode, true
}

func tagValue(tags []string, k string) string {
	for _, t := range tags {
		if v, ok := strings.CutPrefix(t, k+"="); ok {
			return v
		}
	}
	return ""
}

// treeSize is the bytes in the regular files under dir, and how many there are.
func treeSize(dir string) (n int64, files int) {
	filepath.WalkDir(dir, func(_ string, d fs.DirEntry, err error) error {
		if err == nil && d.Type().IsRegular() {
			if fi, err := d.Info(); err == nil {
				n += fi.Size()
				files++
			}
		}
		return nil
	})
	return n, files
}

func syncFS(dir string) error {
	f, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer f.Close()
	return unix.Syncfs(int(f.Fd()))
}

// ---- the agent's side ----

// restoreReady makes the volume x from the backup its order names, for vols.ready, and returns
// the directory to pass into the sandbox. The caller holds v.op.
func (v *vols) restoreReady(x nodeproto.Volume) (string, error) {
	ag, o := v.ag, x.Restore
	r := nodeproto.BackupRun{Volume: x.ID, Run: o.Run, Order: "restore", State: "running"}
	ag.restoreSet(r)
	j := RestoreJob{Dir: ag.o.Dir, VG: ag.o.VolumeGroup, Volume: x.ID, Name: x.Name, Size: x.SizeBytes, Run: o.Run,
		Backup: o.Backup, Mount: v.dir(x.ID), UID: -1, GID: -1, Claimed: v.claimed(), Attached: ag.attachedVolumes(), Logf: ag.logf}
	if u, g, ok := nodeproto.ParseUser(x.Owner); ok {
		j.UID, j.GID = u, g
	}
	if o.KeyID != nil {
		j.RootKeyID = *o.KeyID
	}
	key, err := RepoKey(o.Repository.Key)
	if err != nil {
		r.State, r.Error = "failed", err.Error()
		writeRunRecord(j.recordPath(), r)
		ag.restoreSet(r)
		return "", err
	}
	defer clear(key)
	j.Repo = restic.Repo{Address: o.Repository.Address, Username: o.Repository.Username, Password: o.Repository.Password, Key: key}
	if o.Repository.CAPEM != "" {
		ca := filepath.Join(ag.o.Dir, "backup-ca", o.Run.String()+".pem")
		os.MkdirAll(filepath.Dir(ca), 0o700)
		if err := state.WriteFile(ca, []byte(o.Repository.CAPEM), 0o600); err == nil {
			j.Repo.CACert = ca
			defer os.Remove(ca)
		}
	}
	r = RunRestore(j)
	ag.restoreSet(r)
	if r.State != "done" {
		return "", errors.New(r.Error)
	}
	return filepath.Join(v.dir(x.ID), volume.DataDir), nil
}

// restoreSet keeps a restore run's state for the next report.
func (ag *Agent) restoreSet(r nodeproto.BackupRun) {
	if ag.bk == nil {
		return
	}
	ag.bk.mu.Lock()
	e := ag.bk.runs[r.Run]
	if e == nil {
		e = &runEntry{}
		ag.bk.runs[r.Run] = e
	}
	changed := e.r != r
	e.r, e.sent = r, e.sent && !changed
	ag.bk.mu.Unlock()
	if changed {
		ag.poke()
	}
}

// backupKeyID names a repository's key without revealing it: 16 hex digits of a SHA-256 of the
// label "nextgen backup repository key id\x00" followed by the key. It must equal
// secrets.BackupKeyID, which the control plane and `nextgen backup key check` print. It is
// written out here so that the agent does not import internal/secrets, and with it the store
// (the import rule in scripts/stage4.sh). If the two differ, scripts/backup-node.sh restore fails
// at L5.3, which looks for backup key check's identifier in the agent's wrong-key line.
func backupKeyID(k []byte) string {
	h := sha256.Sum256(append([]byte("nextgen backup repository key id\x00"), k...))
	return hex.EncodeToString(h[:8])
}
