package fakenode

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

// The fake node's backup target (plans/lose-the-machine.md, L6). With a file DIR/backup-target
// whose first line is a directory, the fake node keeps each repository's backups there, one
// JSON file for each repository, named by the repository's last path segment
// (root.home.pg-data.json): each backup's identifier, when it was taken, the store and root
// key's identifier it was tagged with, and its tags as the real node gives them to restic
// (store=, key=, volume= and, for a member of a backup set, set=; release 13, slice L). The
// members of one set run share one time, as the real node's do. Two fake nodes given the same directory share the
// target, as two clusters given the same address do. Each backup written is also one line of
// TARGET/writes: "REPOSITORY store STORE backup ID".
//
// With a target:
//   - a backup run the script answers done is first checked as the real node checks it (the
//     tag check): the newest backup's store tag must be the order's own store, the store the
//     order says it carries on from (continues), or none. Another store's tag fails the run
//     with nothing written, and the report names that store, its backup and when it was taken;
//   - a restore order, on a volume the node makes for the first time, is answered from the
//     target: the backup named, or the newest; with none, the run fails, the volume is not made,
//     and instances that attach it do not start (R0112), and it is tried again at the next Assign.
//
// Without the file, backup runs are answered as before (backups.go), and a restore order fails.
const (
	FileBackupTarget = "backup-target"
	fileTargetWrites = "writes"
)

// targetBackup is one backup at the fake target.
type targetBackup struct {
	ID      string `json:"id"`
	TakenAt string `json:"taken_at"`
	Store   string `json:"store"`
	KeyID   string `json:"key_id"`
	// Tags are the backup's tags as the real node writes them (internal/agent/agent/backup.go,
	// RunBackup and RunSet), for `backup list` to read through restic: store=STORE (none when
	// the order names no store), key=KEYID, volume=NAME, and set=SET for a set's member.
	Tags []string `json:"tags,omitempty"`
}

// target is the fake target's directory, or "".
func (n *Node) target() string {
	b, err := os.ReadFile(filepath.Join(n.Dir, FileBackupTarget))
	if err != nil {
		return ""
	}
	line, _, _ := strings.Cut(string(b), "\n")
	return strings.TrimSpace(line)
}

// repoFile is the file of a repository at the target.
func repoFile(target, address string) string {
	name := address[strings.LastIndex(address, "/")+1:]
	name = strings.Map(func(r rune) rune {
		if r >= 'a' && r <= 'z' || r >= '0' && r <= '9' || r == '.' || r == '-' {
			return r
		}
		return '_'
	}, name)
	return filepath.Join(target, name+".json")
}

func readRepo(target, address string) []targetBackup {
	var bs []targetBackup
	b, err := os.ReadFile(repoFile(target, address))
	if err == nil {
		json.Unmarshal(b, &bs)
	}
	return bs
}

// writeBackup adds one backup to a repository at the target, and its line to TARGET/writes.
func writeBackup(target, address string, b targetBackup) error {
	bs := append(readRepo(target, address), b)
	raw, _ := json.Marshal(bs)
	p := repoFile(target, address)
	if err := os.WriteFile(p+".tmp", raw, 0o644); err != nil {
		return err
	}
	if err := os.Rename(p+".tmp", p); err != nil {
		return err
	}
	f, err := os.OpenFile(filepath.Join(target, fileTargetWrites), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		return err
	}
	defer f.Close()
	_, err = fmt.Fprintf(f, "%s store %s backup %s\n", strings.TrimSuffix(filepath.Base(p), ".json"), b.Store, b.ID)
	return err
}

// otherWriter is the tag check: the newest backup at the repository, when its store is not the
// order's, not the one it carries on from, and not none.
func otherWriter(bs []targetBackup, o *nodeproto.BackupOrder) (targetBackup, bool) {
	if len(bs) == 0 {
		return targetBackup{}, false
	}
	newest := bs[len(bs)-1]
	switch newest.Store {
	case o.Store, "", "none":
		return newest, false
	}
	if o.Continues != "" && newest.Store == o.Continues {
		return newest, false
	}
	return newest, true
}

// targetRun answers a backup run the script says is done, with a target: the tag check, then
// the write. It fills r.
func (n *Node) targetRun(target string, v nodeproto.Volume, r *nodeproto.BackupRun, now time.Time) {
	o := v.Backup
	bs := readRepo(target, o.Repository.Address)
	if newest, other := otherWriter(bs, o); other {
		r.State, r.Store, r.Backup, r.TakenAt = "failed", newest.Store, newest.ID, newest.TakenAt
		r.Error = fmt.Sprintf("the newest backup of %s at the target was written by store %s at %s, and this store does not carry on from it; nothing was sent", v.Name, newest.Store, newest.TakenAt)
		return
	}
	b := targetBackup{ID: backupID(), TakenAt: now.UTC().Format(time.RFC3339Nano), Store: o.Store, KeyID: o.KeyID, Tags: targetTags(v, o)}
	if err := writeBackup(target, o.Repository.Address, b); err != nil {
		r.State, r.Error = "failed", "the fake target: "+err.Error()
		return
	}
	r.State, r.Backup, r.TakenAt, r.SizeBytes, r.Listed, r.Store = "done", b.ID, b.TakenAt, 4096, int64(len(bs)+1), o.Store
}

// targetTags are a backup's tags, as the real node gives them to restic.
func targetTags(v nodeproto.Volume, o *nodeproto.BackupOrder) []string {
	store := o.Store
	if store == "" {
		store = "none"
	}
	tags := []string{"store=" + store, "key=" + o.KeyID, "volume=" + v.Name}
	if o.Set != nil && *o.Set != "" {
		tags = append(tags, "set="+*o.Set)
	}
	return tags
}

// restoreVolume makes the volume v from the backup its restore order names, at the target,
// and keeps the run for the report. It returns "" when the volume is made, else why not.
func (n *Node) restoreVolume(v nodeproto.Volume, now time.Time) string {
	o := v.Restore
	bs := &n.backups
	r := nodeproto.BackupRun{Volume: v.ID, Run: o.Run, Order: "restore", State: "failed"}
	defer func() { bs.runs[runKey{o.Run, v.ID}] = r }()
	target := n.target()
	if target == "" {
		r.Error = fmt.Sprintf("the fake node has no backup target (%s), so it cannot make %s from a backup", FileBackupTarget, v.Name)
		return r.Error
	}
	var pick *targetBackup
	all := readRepo(target, o.Repository.Address)
	for i := range all {
		if o.Backup == "newest" || all[i].ID == o.Backup {
			pick = &all[i]
		}
	}
	if pick == nil {
		r.Error = fmt.Sprintf("the target holds no backup of %s", v.Name)
		if o.Backup != "newest" {
			r.Error = fmt.Sprintf("the target holds no backup %s of %s", o.Backup, v.Name)
		}
		return r.Error
	}
	p := n.volumeFile(v.ID)
	if err := os.MkdirAll(filepath.Dir(p), 0o755); err == nil {
		err = os.WriteFile(p, []byte(pick.ID+"\n"), 0o644)
	}
	r = nodeproto.BackupRun{Volume: v.ID, Run: o.Run, Order: "restore", State: "done", Backup: pick.ID, TakenAt: pick.TakenAt,
		SizeBytes: 4096, Store: pick.Store}
	fmt.Printf("volume %s made from backup %s, taken %s by store %s\n", v.Name, pick.ID, pick.TakenAt, pick.Store)
	return ""
}

// restoreOrdered is the restore runs among vols, so syncBackups keeps their reports.
func restoreOrdered(vols []nodeproto.Volume, ordered map[ident.ID]bool) {
	for _, v := range vols {
		if v.Restore != nil && !v.Restore.Run.IsZero() {
			ordered[v.Restore.Run] = true
		}
	}
}
