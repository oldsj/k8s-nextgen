package member

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"go.etcd.io/raft/v3/raftpb"
	"google.golang.org/protobuf/proto"

	"github.com/oldsj/k8s-nextgen/internal/crashpoint"
	"github.com/oldsj/k8s-nextgen/internal/store/internal/sqlite"
)

// snapshotter takes a log snapshot each time the apply loop wakes it.
func (m *Member) snapshotter() {
	defer m.bgDone.Done()
	for {
		select {
		case <-m.bgStop:
			return
		case <-m.snapWake:
		}
		if _, err := m.Snapshot(); err != nil {
			fmt.Fprintf(os.Stderr, "member: log snapshot: %v\n", err)
		}
	}
}

// Snapshot takes a log snapshot now and returns its index: a checked copy
// of the database, published with the index, term and voters it was
// applied to, after which the log is compacted to it.
func (m *Member) Snapshot() (uint64, error) {
	m.snapMu.Lock()
	defer m.snapMu.Unlock()

	// 1. Copy, sync, check and read the copy. The copy is a long reader:
	// while it runs, the write-ahead log cannot restart.
	tmp := filepath.Join(m.dir, "snap", "copy.data.tmp") // raftlog.Open removes leftovers
	os.Remove(tmp)
	if _, err := m.bg.Exec(`VACUUM INTO ?`, tmp); err != nil {
		return 0, fmt.Errorf("copy: %w", err)
	}
	if err := syncFile(tmp); err != nil {
		return 0, err
	}
	meta, err := checkCopy(tmp)
	if err != nil {
		os.Remove(tmp)
		return 0, err
	}
	crashpoint.Hit("snapshot-copied")
	a := meta.GetIndex()
	if a <= m.lastSnap.Load() {
		os.Remove(tmp)
		return m.lastSnap.Load(), nil
	}

	// 2. Raft panics at restart if a snapshot's index is past the commit
	// index on disk. Raft asks for no sync when only the commit index
	// moves, so ask for one.
	for {
		commit, _ := m.log.Durable()
		if commit >= a {
			break
		}
		if m.log.Written() >= a {
			if err := m.log.Sync(); err != nil {
				fatal("syncing the raft log: %v", err)
			}
			continue
		}
		select {
		case <-m.bgStop:
			os.Remove(tmp)
			return 0, ErrClosed
		case <-time.After(10 * time.Millisecond):
		}
	}

	// 3. Publish, then 4. compact.
	if err := m.log.PublishSnapshot(meta, tmp); err != nil {
		return 0, fmt.Errorf("publish: %w", err)
	}
	crashpoint.Hit("snapshot-published")
	m.lastSnap.Store(a)
	if err := m.log.Compact(a); err != nil {
		return 0, fmt.Errorf("compact: %w", err)
	}
	return a, nil
}

// checkCopy runs quick_check on a database copy and reads the index, term
// and voters it was applied to.
func checkCopy(path string) (*raftpb.SnapshotMetadata, error) {
	db, err := sqlite.OpenCopy(path)
	if err != nil {
		return nil, err
	}
	defer db.Close()
	var check string
	if err := db.QueryRow(`PRAGMA quick_check`).Scan(&check); err != nil {
		return nil, err
	}
	if check != "ok" {
		return nil, fmt.Errorf("copy fails quick_check: %s", check)
	}
	var index, term uint64
	var cs []byte
	if err := db.QueryRow(`SELECT applied_index, applied_term, conf_state FROM store_meta WHERE id = 1`).Scan(&index, &term, &cs); err != nil {
		return nil, err
	}
	if len(cs) == 0 {
		return nil, errors.New("copy holds no voters")
	}
	conf := &raftpb.ConfState{}
	if err := proto.Unmarshal(cs, conf); err != nil {
		return nil, err
	}
	return &raftpb.SnapshotMetadata{ConfState: conf, Index: &index, Term: &term}, nil
}

func syncFile(path string) error {
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer f.Close()
	return f.Sync()
}
