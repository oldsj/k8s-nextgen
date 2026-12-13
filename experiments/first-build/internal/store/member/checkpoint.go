package member

import (
	"encoding/binary"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/crashpoint"
	"github.com/oldsj/k8s-nextgen/internal/store/internal/sqlite"
)

// Checkpoints follow the sizing study (docs/research/store-sizing.md). A
// background goroutine copies the write-ahead log into the database in
// steps of about 1 MiB and syncs the database file after each, because
// SQLite syncs it only when a checkpoint copies the whole log. Once the log
// passes 16 MiB and little is left to copy, the apply loop copies the rest
// between transactions, so its next transaction restarts the log. Past
// 64 MiB the apply loop waits for the background step and copies itself.
//
// Only the apply loop's commits add frames to the log, so each commit wakes
// the goroutine. Otherwise it wakes when the Every floor falls due while
// frames are uncopied, and once a Poll as a fallback. At rest that is one
// wake-up a second; it was a read of the WAL index every millisecond.

// CheckpointPolicy says where write-ahead log checkpoints run.
type CheckpointPolicy interface {
	Background() Background
	// AfterCommit runs on the apply loop after each COMMIT, with mxFrame
	// and nBackfill from the WAL index.
	AfterCommit(logFrames, copied int64) Action
}

// Background is the background goroutine's settings.
type Background struct {
	Poll   time.Duration // how often the goroutine reads the WAL index header when no commit and no floor wakes it; 0 turns it off
	Step   int64         // uncopied frames that start a PASSIVE step; 0 leaves only Every
	Every  time.Duration // a step runs at least this often while any frame is uncopied; 0 turns the floor off
	SyncDB bool          // sync the database file after each step
}

// Action is what the apply loop does after a commit.
type Action int

const (
	None     Action = iota
	Restart         // TryLock; if the background is idle, PASSIVE on the apply connection, so the next write restarts the log
	Backstop        // Lock, waiting for the background; then PASSIVE on the apply connection
)

// Checkpoints is the CheckpointPolicy this package provides. Sizes are in
// bytes, turned into frames with the page size read at open. A size of 0
// turns its trigger off.
type Checkpoints struct {
	Poll                              time.Duration
	Every                             time.Duration
	SyncDB                            bool
	StepBytes, RestartBytes, CapBytes int64

	pageSize int64 // set by the member at open; 4096 until then
}

// DefaultCheckpoints is the sizing study's best combination. The study read
// the WAL index every millisecond; here a commit wakes the goroutine, and Poll
// is only the fallback.
func DefaultCheckpoints() Checkpoints {
	return Checkpoints{
		Poll: time.Second, Every: time.Second, SyncDB: true,
		StepBytes: 1 << 20, RestartBytes: 16 << 20, CapBytes: 64 << 20,
	}
}

func (c Checkpoints) frames(b int64) int64 {
	ps := c.pageSize
	if ps <= 0 {
		ps = 4096
	}
	return (b + ps - 1) / ps
}

func (c Checkpoints) Background() Background {
	return Background{Poll: c.Poll, Step: c.frames(c.StepBytes), Every: c.Every, SyncDB: c.SyncDB}
}

func (c Checkpoints) AfterCommit(logFrames, copied int64) Action {
	if logFrames < copied {
		return None
	}
	step, rst, cp := c.frames(c.StepBytes), c.frames(c.RestartBytes), c.frames(c.CapBytes)
	switch {
	case cp > 0 && (logFrames-copied >= cp || logFrames >= cp):
		return Backstop
	case rst > 0 && logFrames >= rst && logFrames-copied <= step:
		return Restart
	}
	return None
}

// withPageSize gives the policy the database's page size, read at open.
func (c Checkpoints) withPageSize(n int64) CheckpointPolicy { c.pageSize = n; return c }

type pageSized interface {
	withPageSize(int64) CheckpointPolicy
}

// openCheckpointFiles opens the -shm and database files once, after the
// connections. They close only after every connection has closed: closing
// any descriptor of a file drops every POSIX lock the process holds on it,
// SQLite's own included.
func (m *Member) openCheckpointFiles(path string) error {
	if binary.NativeEndian.Uint16([]byte{1, 0}) != 1 {
		return errors.New("member: refusing to start on a big-endian host: the WAL index header is read at fixed offsets, checked only on little-endian hosts")
	}
	var ps int64
	if err := m.db.QueryRow(`PRAGMA page_size`).Scan(&ps); err != nil {
		return err
	}
	if p, ok := m.opts.Checkpoints.(pageSized); ok {
		m.opts.Checkpoints = p.withPageSize(ps)
	}
	var err error
	if m.shm, err = os.Open(path + "-shm"); err != nil {
		return fmt.Errorf("member: opening the WAL index: %w", err)
	}
	if m.dbFile, err = os.OpenFile(path, os.O_RDWR, 0); err != nil {
		return fmt.Errorf("member: opening %s for syncs: %w", filepath.Base(path), err)
	}
	return nil
}

// walIndex reads mxFrame (byte 16) and nBackfill (byte 96) from the WAL
// index header, in the host's byte order. It takes no lock: a torn read
// costs one step too many or too few. PRAGMA wal_checkpoint(NOOP) is not
// used, because it takes the checkpoint lock and returns busy while a
// background step runs.
func (m *Member) walIndex() (mx, bf int64) {
	var b [100]byte
	if _, err := m.shm.ReadAt(b[:], 0); err != nil {
		return 0, 0 // a fresh index is shorter until the first write
	}
	return int64(binary.NativeEndian.Uint32(b[16:])), int64(binary.NativeEndian.Uint32(b[96:]))
}

// checkpointAfterCommit runs on the apply loop between transactions. It
// wakes the background goroutine last, after its own copy if it made one.
func (m *Member) checkpointAfterCommit() {
	defer m.wakeCheckpointer()
	mx, bf := m.walIndex()
	if mx < m.lastMx {
		m.walRestarts.Add(1)
	}
	m.lastMx = mx
	m.noteFrames(mx)
	switch m.opts.Checkpoints.AfterCommit(mx, bf) {
	case Restart:
		if !m.ckMu.TryLock() {
			return // a background step runs; try after the next commit
		}
		m.ckptRestart.Add(1)
	case Backstop:
		m.ckMu.Lock()
		m.ckptBackstop.Add(1)
	default:
		return
	}
	var busy, frames, done int64
	end := crashpoint.During("checkpoint-mid")
	err := m.db.QueryRow(`PRAGMA wal_checkpoint(PASSIVE)`).Scan(&busy, &frames, &done)
	end()
	m.ckMu.Unlock()
	if err != nil {
		checkpointError(err)
		return
	}
	m.ckptApply.Add(1)
}

func (m *Member) noteFrames(frames int64) {
	m.walFrames.Store(frames)
	for {
		p := m.walPeak.Load()
		if frames <= p || m.walPeak.CompareAndSwap(p, frames) {
			return
		}
	}
}

// wakeCheckpointer tells the background goroutine that a commit added
// frames. It never blocks: a wake-up already waiting covers this one too.
func (m *Member) wakeCheckpointer() {
	select {
	case m.ckWake <- struct{}{}:
	default:
	}
}

// checkpointer copies the log in steps on the background connection. It
// reads the WAL index when a commit wakes it, when the Every floor falls due
// while frames are uncopied, and once a Poll when neither has.
func (m *Member) checkpointer() {
	defer m.bgDone.Done()
	b := m.opts.Checkpoints.Background()
	if b.Poll <= 0 {
		return
	}
	t := time.NewTimer(b.Poll)
	defer t.Stop()
	last := time.Now()
	for {
		select {
		case <-m.bgStop:
			return
		case <-m.ckWake:
		case <-t.C:
		}
		m.ckWakes.Add(1)
		next := b.Poll
		if mx, bf := m.walIndex(); mx > bf {
			if (b.Step > 0 && mx-bf >= b.Step) || (b.Every > 0 && time.Since(last) >= b.Every) {
				m.checkpointStep(b.SyncDB)
				last = time.Now()
			}
			// Frames may be left: written since, or held by a reader. The floor
			// falls due Every after the last step, unless a commit comes first.
			if b.Every > 0 {
				next = min(next, max(time.Until(last.Add(b.Every)), time.Millisecond))
			}
		}
		t.Reset(next) // since Go 1.23 a reset timer holds no stale tick
	}
}

// checkpointStep runs one PASSIVE step on the background connection and,
// with syncDB, syncs the database file after it.
func (m *Member) checkpointStep(syncDB bool) {
	var busy, frames, done int64
	m.ckMu.Lock()
	end := crashpoint.During("checkpoint-mid")
	err := m.bg.QueryRow(`PRAGMA wal_checkpoint(PASSIVE)`).Scan(&busy, &frames, &done)
	end()
	m.ckMu.Unlock()
	if err != nil {
		checkpointError(err)
		return
	}
	m.ckptBg.Add(1)
	if syncDB {
		// F_FULLFSYNC on darwin, fsync on Linux. A failed sync may have
		// dropped pages SQLite thinks are written: stop, and let the
		// restart replay from the log.
		if err := m.dbFile.Sync(); err != nil {
			fatal("syncing the database file: %v", err)
		}
		m.dbSyncs.Add(1)
	}
}

// checkpointError ends the process on a storage fault. A checkpoint that
// meets another reports it in its busy column, not as an error.
func checkpointError(err error) {
	if sqlite.IsFault(err) {
		fatal("checkpoint: %v", err)
	}
	fmt.Fprintf(os.Stderr, "member: checkpoint: %v\n", err)
}
