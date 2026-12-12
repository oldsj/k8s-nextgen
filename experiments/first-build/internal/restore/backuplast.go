package restore

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// BackupLastName is the file in the store's directory that says how the store's own backup
// last went at its target off the machine (plans/lose-the-machine.md, "Between L1 and L4").
// `nextgen backup push` writes it, by rename, after each run that tried the target; the server
// reads it as the observation store.backup. A machine with no target off it has none.
const BackupLastName = "backup.last"

// BackupLast is backup.last: one JSON object. Nothing in it is secret: no address, no
// credential, no key, no file's contents.
type BackupLast struct {
	// Time is when the run ended.
	Time time.Time `json:"time"`
	// Index is the store's log index the run's backup holds: the MANIFEST's log_last.
	Index uint64 `json:"index"`
	// ID is the backup's identifier at the target; empty when the run was not ok.
	ID string `json:"id"`
	// OK is true when the target took the backup and then listed it by its identifier.
	OK bool `json:"ok"`
	// Error is one line, with no file name of the backup, no address and no credential; empty
	// when ok.
	Error string `json:"error"`
	// GoodTime and GoodID are the newest good run's: this run's when ok, else carried from the
	// file before, so a run that fails does not hide how old the newest good backup is. Empty
	// when no run has been good.
	GoodTime *time.Time `json:"good_time,omitempty"`
	GoodID   string     `json:"good_id,omitempty"`
}

// ReadBackupLast reads dir's backup.last. A store with none: nil, nil.
func ReadBackupLast(dir string) (*BackupLast, error) {
	b, err := os.ReadFile(filepath.Join(dir, BackupLastName))
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var l BackupLast
	if err := json.Unmarshal(b, &l); err != nil {
		return nil, fmt.Errorf("%s is not a backup.last: %v", filepath.Join(dir, BackupLastName), err)
	}
	return &l, nil
}

// WriteBackupLast writes l as dir's backup.last: beside it, synced, then renamed over it, so a
// reader sees the whole old file or the whole new one. The good fields are carried from the
// file before when l is not ok; the error is cut to one line. Mode 0644: it holds nothing
// secret, and a server that does not run as root reads it.
func WriteBackupLast(dir string, l BackupLast) error {
	if l.OK {
		t := l.Time
		l.GoodTime, l.GoodID, l.Error = &t, l.ID, ""
	} else {
		l.ID = ""
		if prev, err := ReadBackupLast(dir); err == nil && prev != nil {
			l.GoodTime, l.GoodID = prev.GoodTime, prev.GoodID
		}
		l.Error = oneLine(l.Error)
		if l.Error == "" {
			l.Error = "the run failed and said nothing more"
		}
	}
	b, err := json.Marshal(l)
	if err != nil {
		return err
	}
	tmp := filepath.Join(dir, BackupLastName+".tmp")
	os.Remove(tmp)
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o644)
	if err != nil {
		return err
	}
	_, err = f.Write(append(b, '\n'))
	if err == nil {
		err = f.Sync()
	}
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		os.Remove(tmp)
		return err
	}
	if err := os.Rename(tmp, filepath.Join(dir, BackupLastName)); err != nil {
		os.Remove(tmp)
		return err
	}
	return SyncDir(dir)
}

func oneLine(s string) string {
	s = strings.Join(strings.Fields(strings.ReplaceAll(strings.ReplaceAll(s, "\r", " "), "\n", " ")), " ")
	if len(s) > 400 {
		s = s[:400] + "…"
	}
	return s
}

// VerifyAll checks the whole backup against its MANIFEST: every file it names is there, a
// regular file, with the SHA-256 recorded, and the directory holds nothing else but the
// MANIFEST. It returns how many files it checked. The caller checks the MAC first.
func (b *Backup) VerifyAll() (int, error) {
	for rel := range b.M.Files {
		if _, err := b.ReadVerified(rel); err != nil {
			return 0, err
		}
	}
	extra := ""
	err := fs.WalkDir(b.Root.FS(), ".", func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() || p == "MANIFEST" {
			return nil
		}
		if _, ok := b.M.Files[p]; !ok && extra == "" {
			extra = p
		}
		return nil
	})
	if err != nil {
		return 0, err
	}
	if extra != "" {
		return 0, fmt.Errorf("the backup holds %s, which its MANIFEST does not name", extra)
	}
	return len(b.M.Files), nil
}
