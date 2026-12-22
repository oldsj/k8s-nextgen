package evidence

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

// What nodes and the store's own timer say about backups (plans/lose-the-machine.md, L1). Like
// every observation, it is kept in memory and never in the log: controller:backups decides from
// it and writes only its decisions.
const (
	// ObsVolumeBackup is a volume's backup run as its node reports it: a run that appears, or
	// whose state or backup changes, is a change.
	ObsVolumeBackup = "volume.backup"
	// ObsStoreBackup is the store's own backup, as the file backup.last beside the store says:
	// a file whose bytes change, appear or go is a change.
	ObsStoreBackup = "store.backup"
)

// BackupLastName is the file beside the store that the store's backup timer writes after each
// run that tried the outside target (plans/lose-the-machine.md, "Between L1 and L4").
const BackupLastName = "backup.last"

// BackupLast is backup.last's one JSON object: when the run was, the store's log index it
// copied, the backup's identifier at the target, whether it was good and its one line of error,
// and the last good run's time and identifier, carried over a failed run. It is the same
// object as restore.BackupLast (internal/restore/backuplast.go, L4's file), declared here
// until the two are joined. Times are RFC 3339; the index is kept as it is written.
type BackupLast struct {
	Time     string          `json:"time"`
	Index    json.RawMessage `json:"index"`
	ID       string          `json:"id"`
	OK       bool            `json:"ok"`
	Error    string          `json:"error"`
	GoodTime string          `json:"good_time"`
	GoodID   string          `json:"good_id"`
}

// Good is the newest good run's time and identifier the file names: the run's own when it was
// good, else the one carried over it. Zero when the file names none, or its time does not read.
func (b BackupLast) Good() (time.Time, string) {
	at, id := b.GoodTime, b.GoodID
	if at == "" && b.OK {
		at, id = b.Time, b.ID
	}
	t, err := time.Parse(time.RFC3339Nano, at)
	if err != nil {
		return time.Time{}, ""
	}
	return t, id
}

// StoreBackup is what the server last read of backup.last.
type StoreBackup struct {
	Last  BackupLast
	Found bool   // the file is there and its object reads
	Err   string // the file is there and does not read: why, in one line
}

// SetBackups keeps a node's last reported backup and restore runs. A run that is new, or whose
// state or backup differs from the last report's, is a change. A run the node no longer reports
// is not: its order is gone, and the decision that ended the order already read how it ended.
//
// Runs are kept by run and volume (release 13, T1): the orders of a backup set share the lead's
// run, so one run has a report for each member.
func (s *Store) SetBackups(node string, sess nodeproto.SessionNo, seq uint64, runs []nodeproto.BackupRun) {
	m := map[ident.ID]nodeproto.BackupRun{}
	for _, r := range runs {
		m[runVolume(r.Run, r.Volume)] = r
	}
	var changed []Change
	s.mu.Lock()
	if s.runs == nil {
		s.runs = map[string]map[ident.ID]nodeproto.BackupRun{}
	}
	old := s.runs[node]
	for id, r := range m {
		if o, ok := old[id]; !ok || o.State != r.State || o.Backup != r.Backup {
			changed = append(changed, Change{Observation: ObsVolumeBackup, Volume: r.Volume, Node: node, Session: sess, Seq: seq})
		}
	}
	s.runs[node] = m
	s.mu.Unlock()
	s.changed(changed)
}

// BackupRun is the run of the volume vol as its node last reported it, if it did.
func (s *Store) BackupRun(node string, run, vol ident.ID) (nodeproto.BackupRun, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	r, ok := s.runs[node][runVolume(run, vol)]
	return r, ok
}

// runVolume is the key of one volume's report of one run: the first 16 bytes of a hash of the
// two identities.
func runVolume(run, vol ident.ID) ident.ID {
	h := sha256.Sum256(append(run[:], vol[:]...))
	return ident.ID(h[:16])
}

// StoreBackup is what was last read of backup.last.
func (s *Store) StoreBackup() StoreBackup {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.storeBackup
}

// WatchStoreBackup reads the file at path now and then every period until ctx ends. A read
// whose bytes differ from the last one's, including a file that appears or goes, is a change.
// The timer replaces the file by rename, so a read sees one whole object or the one before it.
func (s *Store) WatchStoreBackup(ctx context.Context, path string, every time.Duration) {
	s.mu.Lock()
	s.asks.lastPath = path // backup.request goes beside it (asks.go)
	s.mu.Unlock()
	s.readStoreBackup(path)
	go func() {
		t := time.NewTicker(every)
		defer t.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-t.C:
				s.readStoreBackup(path)
			}
		}
	}()
}

// maxBackupLast bounds what is read of backup.last: one small object.
const maxBackupLast = 64 << 10

func (s *Store) readStoreBackup(path string) {
	var sb StoreBackup
	raw := ""
	b, err := os.ReadFile(path)
	switch {
	case errors.Is(err, fs.ErrNotExist):
	case err != nil:
		raw, sb.Err = "error", oneLine(err.Error())
	case len(b) > maxBackupLast:
		raw, sb.Err = string(b[:256]), "backup.last is larger than one small object"
	default:
		raw = string(b)
		if err := json.Unmarshal(b, &sb.Last); err != nil {
			sb.Last, sb.Err = BackupLast{}, "backup.last does not read: "+oneLine(err.Error())
		} else {
			sb.Found = true
		}
	}
	s.mu.Lock()
	same := raw == s.storeRaw
	s.storeRaw, s.storeBackup = raw, sb
	s.mu.Unlock()
	if !same {
		s.changed([]Change{{Observation: ObsStoreBackup}})
	}
}

// oneLine cuts s to one line of at most 200 bytes.
func oneLine(s string) string {
	for i, c := range s {
		if c == '\n' || c == '\r' {
			s = s[:i]
			break
		}
	}
	if len(s) > 200 {
		s = s[:200]
	}
	return s
}
