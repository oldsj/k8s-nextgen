// Package member is one store member: a Raft log on disk, the Raft loop,
// and the apply loop that is the only writer to the member's SQLite
// database. Entries carry an opaque payload, which the Applier interprets.
//
// Under the member's directory: raft/ and snap/ hold the log (package
// raftlog), state.db the database, LOCK keeps a second process out.
package member

import (
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"go.etcd.io/raft/v3"
	"go.etcd.io/raft/v3/raftpb"

	"github.com/oldsj/k8s-nextgen/internal/store/internal/sqlite"
	"github.com/oldsj/k8s-nextgen/internal/store/raftlog"
)

// Reply is what a proposer hears once its entry is applied.
type Reply struct {
	Index  uint64
	Result []byte
	Failed string // the applier's reason when the entry failed; "" when applied
}

// Entry is one applied log entry, as a subscriber sees it.
type Entry struct {
	Index    uint64
	Payload  []byte
	Internal bool   // Raft's own entry (empty or voter change), with no payload
	Failed   string // the applier's reason when the entry failed
}

// Applier gives entries their meaning. Apply must be deterministic. An
// error or a panic fails the entry: its writes roll back and it is
// recorded as failed, the same way on every member.
type Applier interface {
	Apply(tx Tx, index uint64, payload []byte) (result []byte, err error)
}

// Chain is the log's chain at index i, in hex: ErrCompacted below the newest snapshot.
func (m *Member) Chain(i uint64) (string, error) {
	c, ok := m.log.ChainAt(i)
	if !ok {
		return "", ErrCompacted
	}
	return c, nil
}

// Options are a member's settings. Zero values take the defaults.
type Options struct {
	Checkpoints   CheckpointPolicy // DefaultCheckpoints()
	SnapshotEvery uint64           // 10,000 entries
	Readers       int              // read-only connections for Read; 8 (the store splits them, 4 and 4)
	// DBCheck is how the database is checked at every start, before the member trusts it.
	// "rebuild", the default, trusts state.db only after a clean stop whose recorded SHA-256
	// the file still has (see clean.go); after any other stop it rebuilds the database from
	// the log snapshot and the log without reading the pages. "full" (PRAGMA
	// integrity_check), "quick" (quick_check) and "off" check the pages instead and rebuild
	// only on damage they find; they serve pages that reverted to an older valid copy.
	DBCheck string
	// Log is what the Raft log keeps below its newest snapshot (sealed segments in
	// raft/history) and the size at which a live segment is sealed. Zero fields take
	// raftlog.DefaultRetention(): 64 MiB segments, kept 7 days or 8 GB.
	Log raftlog.Retention
	// AcceptLogLoss starts even when the log ends below what state.db, the clean-stop
	// marker or the log's own hard state show it reached, dropping the missing entries and
	// saying so. Without it such a start is refused and nothing is changed.
	AcceptLogLoss bool
	// Stamp is this release. Each apply transaction writes it with the applied index in
	// store_stamp, and a database whose stamp fails stampProblem's tests is rebuilt at start,
	// as a damaged one is: another release's applier may have written it
	// (plans/write-budgets.md, slice 2). 0 writes and checks no stamp.
	Stamp int64
	// SameRelease is not read. The member judges every database's stamp by that database's
	// own cluster version (stampProblem), never by a flag set from another file
	// (plans/release-12.md, "Build log: the check of the start that refused, and its fix").
	SameRelease bool
}

// Status is a member's state for display.
type Status struct {
	ID, Leader, Term                       uint64
	Voters                                 []uint64
	Applied, Commit, FirstIndex, LastIndex uint64
	Snapshot                               uint64        // the newest log snapshot's index, 0 if none
	RebuiltFrom                            uint64        // the snapshot the database was rebuilt from at open, 0 if none
	LogKeptFirst                           uint64        // the first index the log still has on disk, sealed or live
	LogHistory                             string        // missing or replaced history found at open, "" if none
	DBCheck                                string        // the start's check: "full", "quick", "off" or "rebuild"
	LastStop                               string        // "clean", or why the files do not show a clean stop
	DBCheckTime                            time.Duration // how long it took
	DBDamage                               string        // what a failed check found, "" if none
	WALFrames, WALPeak                     int64         // mxFrame now, and its highest since open
	WALRestarts                            int64         // times mxFrame fell after a commit
	CheckpointsBackground                  int64
	CheckpointsApplyLoop                   int64 // restart plus backstop
	CheckpointsRestart                     int64
	CheckpointsBackstop                    int64
	DBSyncs                                int64 // database file syncs after background steps
	Pragmas                                string
	LogSync                                string
}

var (
	ErrCompacted     = errors.New("member: index is below the log's first entry")
	ErrClosed        = errors.New("member: closed")
	ErrDropped       = errors.New("member: proposal dropped; it will not apply")
	ErrLeaderChanged = errors.New("member: leadership changed; the entry may or may not apply")

	// ErrHalt, wrapped in an applier's error, stops the member as an
	// undecodable envelope does, instead of recording a failed entry
	// (ADR 0020: a member halts at any log entry it cannot decode).
	ErrHalt = errors.New("halt")
)

// CrashPoints are the crash points this package declares.
var CrashPoints = []string{
	"log-synced", "apply-before", "apply-mid", "apply-after",
	"checkpoint-mid", "snapshot-copied", "snapshot-published",
}

const (
	memberID        = 1
	envelopeVersion = 1
	envelopeSize    = 1 + 16 // version, proposal ID
)

// Member is one store member.
type Member struct {
	dir     string
	lock    *os.File
	log     *raftlog.Log
	node    raft.Node
	db, bg  *sql.DB // the apply loop's connection, and the background one
	readers *sql.DB // the reader pool, for Read
	// proposeMu orders payload building with raft's intake (ProposeFunc).
	proposeMu sync.Mutex
	applier   Applier
	opts      Options

	applyq    chan *group
	stop      chan struct{} // closed to stop the Raft loop
	raftDone  chan struct{}
	applyDone chan struct{}
	bgStop    chan struct{} // closed to stop the checkpointer and snapshotter
	bgDone    sync.WaitGroup
	snapWake  chan struct{}
	snapMu    sync.Mutex // one log snapshot at a time

	idPrefix [8]byte
	idNext   atomic.Uint64

	applied      atomic.Uint64
	lastSnap     atomic.Uint64
	walFrames    atomic.Int64
	walPeak      atomic.Int64
	ckptBg       atomic.Int64
	ckptApply    atomic.Int64
	ckptRestart  atomic.Int64
	ckptBackstop atomic.Int64
	walRestarts  atomic.Int64
	dbSyncs      atomic.Int64
	lastMx       int64      // the apply loop's last mxFrame
	ckMu         sync.Mutex // one checkpoint at a time, background or apply loop
	shm, dbFile  *os.File   // opened once; closed after the connections
	rebuiltFrom  uint64
	dbCheckTime  time.Duration
	dbDamage     string
	lastStop     string
	pragmas      string

	// Each of the apply loop's commits wakes the checkpointer (checkpoint.go).
	ckWake  chan struct{}
	ckWakes atomic.Int64 // the checkpointer's wake-ups, read by its test

	mu      sync.Mutex
	closed  bool
	leader  bool
	waiters map[[16]byte]chan answer
	subs    []*subscriber
}

type answer struct {
	reply Reply
	err   error
}

// group is the committed entries of one Ready, handed to the apply loop.
type group struct {
	ents []*raftpb.Entry
	done chan struct{} // closed once they are applied
}

// Open opens the member in dir, or bootstraps it if dir holds no log,
// rebuilds the database if it must, and returns once the member leads.
func Open(dir string, a Applier, o Options) (*Member, error) {
	if o.Checkpoints == nil {
		o.Checkpoints = DefaultCheckpoints()
	}
	if o.SnapshotEvery == 0 {
		o.SnapshotEvery = 10_000
	}
	if o.Readers == 0 {
		o.Readers = 8
	}
	switch o.DBCheck {
	case "":
		o.DBCheck = "rebuild"
	case "full", "quick", "off", "rebuild":
	default:
		return nil, fmt.Errorf("member: the database check is full, quick, off or rebuild, not %q", o.DBCheck)
	}
	// The format checks read only, before the clean-stop marker is taken or anything
	// is opened for writing, so a refused store is left exactly as it was.
	// Slice 2 (B): the segment and snapshot headers.
	if err := raftlog.CheckFormat(dir); err != nil {
		return nil, err
	}
	// Slice 1 (A): store_meta's format, read through a read-only connection.
	if err := checkMetaFormat(dir); err != nil {
		return nil, err
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return nil, err
	}
	m := &Member{
		dir: dir, applier: a, opts: o,
		applyq:    make(chan *group, 64),
		stop:      make(chan struct{}),
		raftDone:  make(chan struct{}),
		applyDone: make(chan struct{}),
		bgStop:    make(chan struct{}),
		snapWake:  make(chan struct{}, 1),
		ckWake:    make(chan struct{}, 1),
		waiters:   map[[16]byte]chan answer{},
	}
	if _, err := rand.Read(m.idPrefix[:]); err != nil {
		return nil, err
	}
	ok := false
	defer func() {
		if !ok {
			m.closeFiles(nil)
		}
	}()
	if err := m.lockDir(); err != nil {
		return nil, err
	}
	var err error
	// A clean stop's marker proves the log held every entry up to the index it
	// records, so the log may not be cut below it.
	// state.db's applied index, read before the database is opened or rebuilt, is evidence
	// too: an entry is applied only after it is in the log.
	ev := raftlog.Evidence{Clean: peekCleanIndex(dir), DBApplied: peekDBApplied(dir), AcceptLoss: o.AcceptLogLoss}
	if m.log, err = raftlog.OpenSynced(dir, ev, o.Log); err != nil {
		// raftlog's lines for a newest log snapshot it cannot read begin with the file's path.
		if strings.HasPrefix(err.Error(), filepath.Join(dir, "snap")+string(filepath.Separator)) {
			return nil, fmt.Errorf("member: refusing to start: the newest log snapshot cannot be read: %v; %s", err, m.damagedSnapshotTail())
		}
		return nil, err
	}
	if err := m.openDatabase(); err != nil {
		return nil, err
	}
	if s, ok := m.log.LastSnapshot(); ok {
		m.lastSnap.Store(s.GetIndex())
	}

	cfg := &raft.Config{
		ID:                        memberID,
		ElectionTick:              10,
		HeartbeatTick:             1,
		Storage:                   m.log.Storage(),
		MaxSizePerMsg:             1 << 20,
		MaxInflightMsgs:           256,
		MaxCommittedSizePerReady:  8 << 20,
		MaxUncommittedEntriesSize: 64 << 20,
		CheckQuorum:               true,
		PreVote:                   true,
		// Applied stays unset, so raft hands back every committed entry
		// after the snapshot, voter changes included. The apply loop skips
		// what the database already holds but still applies the voters.
	}
	if m.log.Fresh() {
		m.node = raft.StartNode(cfg, []raft.Peer{{ID: memberID}})
	} else {
		m.node = raft.RestartNode(cfg)
	}
	go m.raftLoop()
	go m.applyLoop()
	m.bgDone.Add(2)
	go m.checkpointer()
	go m.snapshotter()

	// A one-member election need not wait out the election timeout.
	for deadline := time.Now().Add(10 * time.Second); !m.isLeader(); {
		if time.Now().After(deadline) {
			ok = true // Close closes the files
			m.Close()
			return nil, errors.New("member: did not become leader within 10 s")
		}
		m.node.Campaign(context.Background())
		time.Sleep(100 * time.Millisecond)
	}
	ok = true
	return m, nil
}

// openDatabase refuses a database that does not fit the log, rebuilds one
// that is missing, damaged or behind the newest log snapshot, and opens
// both connections.
func (m *Member) openDatabase() error {
	st := m.log.Storage()
	hs, _, _ := st.InitialState()
	first, _ := st.FirstIndex()
	last, _ := st.LastIndex()
	snapIndex := first - 1
	if hs.GetCommit() > last {
		return fmt.Errorf("member: refusing to start: the hard state's commit %d is past the last log entry %d", hs.GetCommit(), last)
	}
	if hs.GetCommit() < snapIndex {
		return fmt.Errorf("member: refusing to start: the hard state's commit %d is below the log snapshot at %d", hs.GetCommit(), snapIndex)
	}

	path := filepath.Join(m.dir, "state.db")
	// Take the clean-stop marker before state.db is opened, so a crash from here on
	// leaves none.
	marker, err := m.takeCleanMarker()
	if err != nil {
		return err
	}
	m.lastStop = whyUnclean(marker, path)
	if m.opts.DBCheck == "rebuild" && m.lastStop == "" {
		start := time.Now()
		sum, err := fileSHA256(path)
		m.dbCheckTime = time.Since(start)
		switch {
		case err != nil:
			m.lastStop = err.Error()
		case sum != marker.DBSHA256:
			m.lastStop = "state.db's SHA-256 is not the one written at the clean stop"
			m.dbDamage = "state.db changed after the clean stop: its SHA-256 is not the one recorded then"
		}
	}
	var applied, term uint64
	problem := ""
	if _, err := os.Stat(path); err != nil {
		problem = "missing"
	} else if m.opts.DBCheck == "rebuild" && m.lastStop != "" {
		// After a stop that was not clean, state.db is not read at all: a disk that
		// acknowledged a flush it did not do can leave pages that are well formed but
		// stale, which no check of the pages can see.
		problem = "the last stop was not clean: " + m.lastStop
	} else if db, err := sqlite.Open(path, false); err != nil {
		problem = err.Error()
		m.dbDamage = problem
	} else {
		applied, term, err = readApplied(db)
		how := m.opts.DBCheck
		if how == "rebuild" {
			how = "off" // its bytes are the ones written at the clean stop
			if err == nil && (applied != marker.AppliedIndex || term != marker.AppliedTerm) {
				err = fmt.Errorf("the last stop was not clean: state.db applied %d at term %d, but the clean-stop marker says %d at term %d",
					applied, term, marker.AppliedIndex, marker.AppliedTerm)
			}
		}
		if err == nil {
			// A database that opens and fits the log may still have lost pages: a disk that
			// acknowledged a flush it did not do. Check the pages before trusting them.
			start := time.Now()
			err = checkPages(db, how)
			m.dbCheckTime += time.Since(start) // with rebuild, after the hash
		}
		if err != nil {
			m.dbDamage = err.Error()
		}
		if err == nil {
			problem, _, _ = m.stampProblem(db, applied)
		}
		db.Close()
		if err != nil {
			problem = err.Error()
		}
	}
	if problem == "" && m.log.Fresh() && applied > 0 {
		return fmt.Errorf("member: refusing to start: the log is empty but %s has applied index %d", path, applied)
	}
	if problem != "" || applied < snapIndex {
		if problem == "" {
			problem = fmt.Sprintf("applied index %d is behind the log snapshot at %d", applied, snapIndex)
		}
		if err := m.rebuild(path, snapIndex, problem); err != nil {
			return err
		}
	}

	if m.db, err = sqlite.Open(path, false); err != nil {
		return err
	}
	if err := createStoreTables(m.db); err != nil {
		return err
	}
	if m.opts.Stamp != 0 {
		for _, q := range []string{stampTable, `INSERT OR IGNORE INTO store_stamp VALUES (1, 0, 0)`} {
			if _, err := m.db.Exec(q); err != nil {
				return err
			}
		}
	}
	if applied, term, err = readApplied(m.db); err != nil {
		return err
	}
	if applied > last {
		return fmt.Errorf("member: refusing to start: the database's applied index %d is past the last log entry %d", applied, last)
	}
	if applied > 0 {
		if t, err := st.Term(applied); err != nil || t != term {
			return fmt.Errorf("member: refusing to start: the database applied index %d at term %d, but the log holds term %d there (%v)", applied, term, t, err)
		}
	}
	m.applied.Store(applied)
	if m.bg, err = sqlite.Open(path, true); err != nil {
		return err
	}
	if m.pragmas, err = readPragmas(m.db, m.bg); err != nil {
		return err
	}
	if m.readers, err = sqlite.OpenReader(path, m.opts.Readers); err != nil {
		return err
	}
	return m.openCheckpointFiles(path)
}

// rebuild replaces the database with the newest log snapshot's copy, or
// with nothing when there is no snapshot, in which case the log still
// begins at index 1. The copy is judged where it lies, before anything of
// the stopped store is removed (judgeSnapshot), so a refused start leaves
// state.db and its files as they were. Then the old database goes first,
// so a crash part way leaves it missing, never mixed with another's
// write-ahead log.
func (m *Member) rebuild(path string, snapIndex uint64, why string) error {
	if snapIndex > 0 || !m.log.Fresh() {
		fmt.Fprintf(os.Stderr, "member: rebuilding %s: %s\n", path, why)
	}
	src := ""
	if snapIndex > 0 {
		var err error
		if src, err = m.log.SnapshotData(); err != nil {
			return fmt.Errorf("member: refusing to start: the newest log snapshot, at %d, is damaged: %v; %s", snapIndex, err, m.damagedSnapshotTail())
		}
		if err := m.judgeSnapshot(src, snapIndex); err != nil {
			return err
		}
	}
	for _, p := range []string{path, path + "-wal", path + "-shm", path + "-journal"} {
		if err := os.Remove(p); err != nil && !os.IsNotExist(err) {
			return err
		}
	}
	if err := syncDir(m.dir); err != nil {
		return err
	}
	if src == "" {
		return nil
	}
	tmp := path + ".tmp"
	if err := copyFileSynced(src, tmp); err != nil {
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		return err
	}
	m.rebuiltFrom = snapIndex
	return syncDir(m.dir)
}

// judgeSnapshot judges the newest log snapshot's copy at src before a rebuild puts it in place,
// reading it where it lies through a connection that changes nothing (sqlite.OpenCopy): its
// stamp, by the copy's own cluster version (stampProblem), and its pages when a page check
// found state.db damaged. A refusal leaves the directory as it was. Rebuilding from the log's
// start below a snapshot is not built.
func (m *Member) judgeSnapshot(src string, snapIndex uint64) error {
	db, err := sqlite.OpenCopy(src)
	if err != nil {
		return err
	}
	defer db.Close()
	if m.opts.Stamp != 0 {
		applied, _, err := readApplied(db)
		why, rel, cv := m.stampProblem(db, applied)
		if m.newerStore(db) {
			why = "" // the release plan refuses it
		}
		if err == nil && why != "" {
			err = errors.New(why)
		}
		if err != nil {
			return fmt.Errorf("member: refusing to start: the log snapshot at %d was not written by this release's applier (%v); this build does not rebuild from the log below a snapshot", snapIndex, err)
		}
		if rel != 0 && rel < m.opts.Stamp && cv < m.opts.Stamp {
			fmt.Fprintf(os.Stderr, "member: the log snapshot at %d is release %d's, at cluster version %d, from before this release's finalize: release %d goes on from it and applies the log after it, as on a store it brings forward\n",
				snapIndex, rel, cv, m.opts.Stamp)
		}
	}
	if m.dbDamage != "" && m.opts.DBCheck != "rebuild" {
		// The snapshot's copy must not be damaged too. (With rebuild, its SHA-256 was
		// checked against the snapshot's own just before, which covers every byte.)
		if err := checkPages(db, m.opts.DBCheck); err != nil {
			return fmt.Errorf("member: refusing to start: the log snapshot's copy at %d is damaged too: %v; %s", snapIndex, err, m.damagedSnapshotTail())
		}
	}
	return nil
}

// damagedSnapshotTail ends each refusal for a newest log snapshot that is damaged with what to
// do about it.
func (m *Member) damagedSnapshotTail() string {
	return fmt.Sprintf("restore the store from its backup (nextgen restore --from), and remove nothing in %s by hand: this build rebuilds only from the newest log snapshot and the log after it, never from an older snapshot", m.dir)
}

// createStoreTables creates the store's own two tables. Every other table
// is created by entries, through the applier.
func createStoreTables(db *sql.DB) error {
	tx, err := db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	for _, q := range []string{
		`CREATE TABLE IF NOT EXISTS store_meta (
			id INTEGER PRIMARY KEY CHECK (id = 1),
			format INTEGER NOT NULL,
			applied_index INTEGER NOT NULL,
			applied_term INTEGER NOT NULL,
			conf_state BLOB)`,
		`CREATE TABLE IF NOT EXISTS store_failed_entries (idx INTEGER PRIMARY KEY, reason TEXT NOT NULL)`,
		fmt.Sprintf(`INSERT OR IGNORE INTO store_meta VALUES (1, %d, 0, 0, NULL)`, Format),
	} {
		if _, err := tx.Exec(q); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// readApplied reads the applied index and its term; a database without
// store_meta has applied nothing.
// CheckFile runs the start's page check on the database file at path, and says how long it
// took. It is for measuring the check; a member runs it itself at every start.
func CheckFile(path, how string) (time.Duration, error) {
	db, err := sqlite.Open(path, false)
	if err != nil {
		return 0, err
	}
	defer db.Close()
	start := time.Now()
	err = checkPages(db, how)
	return time.Since(start), err
}

// checkPages runs SQLite's page check: integrity_check for "full" (or ""), quick_check for
// "quick", nothing for "off". quick_check does not compare indexes with their tables, which is
// the damage lost pages can leave. It returns the first lines the check reports.
func checkPages(db *sql.DB, how string) error {
	pragma := "integrity_check"
	switch how {
	case "", "full":
	case "quick":
		pragma = "quick_check"
	case "off":
		return nil
	default:
		return fmt.Errorf("member: unknown database check %q", how)
	}
	rows, err := db.Query(`PRAGMA ` + pragma + `(10)`)
	if err != nil {
		return fmt.Errorf("%s: %v", pragma, err)
	}
	defer rows.Close()
	var lines []string
	for rows.Next() {
		var l string
		if err := rows.Scan(&l); err != nil {
			return fmt.Errorf("%s: %v", pragma, err)
		}
		lines = append(lines, l)
	}
	if err := rows.Err(); err != nil {
		return fmt.Errorf("%s: %v", pragma, err)
	}
	if len(lines) == 1 && lines[0] == "ok" {
		return nil
	}
	return fmt.Errorf("%s found damage: %s", pragma, strings.Join(lines, "; "))
}

func readApplied(db *sql.DB) (index, term uint64, err error) {
	var n int
	if err := db.QueryRow(`SELECT count(*) FROM sqlite_schema WHERE name = 'store_meta'`).Scan(&n); err != nil || n == 0 {
		return 0, 0, err
	}
	var format int
	err = db.QueryRow(`SELECT format, applied_index, applied_term FROM store_meta WHERE id = 1`).Scan(&format, &index, &term)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, 0, nil
	}
	if err == nil && format != Format {
		err = fmt.Errorf("member: store_meta format %d is not this release's %d", format, Format)
	}
	return index, term, err
}

// Format is the store's format: entry format 2, with the database's tables to match. A
// store in another format is refused at start, not migrated (foundation slice 1).
const Format = 2

// checkMetaFormat refuses a state.db whose store_meta holds another format. It opens the file
// read-only and changes nothing (peekOpen), so a refused store is left as it was. A missing
// file, or one without store_meta, is a new store.
func checkMetaFormat(dir string) error {
	path := filepath.Join(dir, "state.db")
	if _, err := os.Stat(path); err != nil {
		return nil
	}
	db, err := peekOpen(path)
	if err != nil {
		return err
	}
	defer db.Close()
	var n, format int
	if err := db.QueryRow(`SELECT count(*) FROM sqlite_schema WHERE name = 'store_meta'`).Scan(&n); err != nil || n == 0 {
		return nil // Open reports a file it cannot read
	}
	if err := db.QueryRow(`SELECT format FROM store_meta WHERE id = 1`).Scan(&format); err != nil {
		return nil
	}
	switch {
	case format < Format:
		return &raftlog.FormatError{Msg: fmt.Sprintf("%s holds a store in format %d (store_meta in state.db); this release reads format %d only. Stores are disposable until v0.1.0: remove %s and start again.", dir, format, Format, dir)}
	case format > Format:
		return &raftlog.FormatError{Msg: fmt.Sprintf("%s holds a store in format %d (store_meta in state.db), newer than this release's %d.", dir, format, Format)}
	}
	return nil
}

// peekOpen opens state.db at path read-only, for a look before the member opens it. With no
// write-ahead log left, or an empty one, as after a clean stop, the file is read as immutable,
// so no -wal or -shm file is made beside it. With one, it is read through it, and SQLite writes
// its shared-memory index, state.db-shm, which holds no data. store.refuseNewer opens it alike.
func peekOpen(path string) (*sql.DB, error) {
	mode := "mode=ro&immutable=1"
	if fi, err := os.Stat(path + "-wal"); err == nil && fi.Size() > 0 {
		mode = "mode=ro"
	}
	return sql.Open("sqlite", "file:"+path+"?"+mode)
}

// peekDBApplied is state.db's applied index, read through a read-only connection; 0 when
// the file is missing or cannot be read, which is no evidence either way.
func peekDBApplied(dir string) uint64 {
	path := filepath.Join(dir, "state.db")
	if _, err := os.Stat(path); err != nil {
		return 0
	}
	db, err := peekOpen(path)
	if err != nil {
		return 0
	}
	defer db.Close()
	var i uint64
	if err := db.QueryRow(`SELECT applied_index FROM store_meta WHERE id = 1`).Scan(&i); err != nil {
		return 0
	}
	return i
}

// readPragmas reads the settings back from both connections.
func readPragmas(db, bg *sql.DB) (string, error) {
	names := []string{"journal_mode", "synchronous", "wal_autocheckpoint", "journal_size_limit", "busy_timeout", "cache_size"}
	if runtime.GOOS == "darwin" {
		names = append(names, "fullfsync", "checkpoint_fullfsync")
	}
	var out []string
	for _, n := range names {
		var a, b string
		if err := db.QueryRow("PRAGMA " + n).Scan(&a); err != nil {
			return "", err
		}
		if err := bg.QueryRow("PRAGMA " + n).Scan(&b); err != nil {
			return "", err
		}
		if a == b {
			out = append(out, n+"="+a)
		} else {
			out = append(out, n+"="+a+"/"+b)
		}
	}
	return strings.Join(out, " "), nil
}

// Propose proposes payload and returns once its entry is applied or has
// failed. An error leaves it unknown whether the entry will apply, except
// ErrDropped and ErrClosed before the proposal was made.
func (m *Member) Propose(ctx context.Context, payload []byte) (Reply, error) {
	return m.ProposeFunc(ctx, func() ([]byte, error) { return payload, nil })
}

// ProposeFunc is Propose with the payload built by build, under a lock held until raft has
// taken the proposal. So payloads are built in log order, and build may stamp a value that
// must never decrease along the log (foundation slice 1: the commit and running times).
func (m *Member) ProposeFunc(ctx context.Context, build func() ([]byte, error)) (Reply, error) {
	var id [16]byte
	copy(id[:8], m.idPrefix[:])
	binary.LittleEndian.PutUint64(id[8:], m.idNext.Add(1))
	ch := make(chan answer, 1)
	m.mu.Lock()
	if m.closed {
		m.mu.Unlock()
		return Reply{}, ErrClosed
	}
	m.waiters[id] = ch
	m.mu.Unlock()

	m.proposeMu.Lock()
	payload, err := build()
	if err != nil {
		m.proposeMu.Unlock()
		m.forget(id)
		return Reply{}, err
	}
	data := make([]byte, 0, envelopeSize+len(payload))
	data = append(data, envelopeVersion)
	data = append(data, id[:]...)
	data = append(data, payload...)
	err = m.node.Propose(ctx, data)
	m.proposeMu.Unlock()
	if err != nil {
		m.forget(id)
		if errors.Is(err, raft.ErrProposalDropped) {
			return Reply{}, ErrDropped
		}
		return Reply{}, err
	}
	select {
	case a := <-ch:
		return a.reply, a.err
	case <-ctx.Done():
		m.forget(id)
		return Reply{}, ctx.Err()
	}
}

func (m *Member) forget(id [16]byte) {
	m.mu.Lock()
	delete(m.waiters, id)
	m.mu.Unlock()
}

// releaseWaiters answers every waiting proposer with err.
func (m *Member) releaseWaiters(err error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	for id, ch := range m.waiters {
		ch <- answer{err: err}
		delete(m.waiters, id)
	}
}

// Applied returns the last index the apply loop committed.
func (m *Member) Applied() uint64 { return m.applied.Load() }

// Status returns the member's state for display.
func (m *Member) Status() Status {
	rs := m.node.Status()
	st := m.log.Storage()
	first, _ := st.FirstIndex()
	last, _ := st.LastIndex()
	voters := rs.Config.Voters[0].Slice()
	slices.Sort(voters)
	logSync := "fsync"
	if runtime.GOOS == "darwin" {
		logSync = "F_FULLFSYNC" // Go's File.Sync on macOS
	}
	return Status{
		ID: memberID, Leader: rs.Lead, Term: rs.HardState.GetTerm(), Voters: voters,
		Applied: m.applied.Load(), Commit: rs.HardState.GetCommit(), FirstIndex: first, LastIndex: last,
		Snapshot: m.lastSnap.Load(), RebuiltFrom: m.rebuiltFrom, LogKeptFirst: m.log.KeptFirst(), LogHistory: m.log.HistoryProblem(),
		DBCheck: m.opts.DBCheck, DBCheckTime: m.dbCheckTime, DBDamage: m.dbDamage, LastStop: m.lastStopText(),
		WALFrames: m.walFrames.Load(), WALPeak: m.walPeak.Load(),
		WALRestarts:           m.walRestarts.Load(),
		CheckpointsBackground: m.ckptBg.Load(), CheckpointsApplyLoop: m.ckptApply.Load(),
		CheckpointsRestart: m.ckptRestart.Load(), CheckpointsBackstop: m.ckptBackstop.Load(),
		DBSyncs: m.dbSyncs.Load(),
		Pragmas: m.pragmas, LogSync: logSync,
	}
}

func (m *Member) isLeader() bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.leader
}

// Close stops proposals, lets the apply loop finish what it was handed,
// and releases waiting proposers with ErrClosed.
func (m *Member) Close() error {
	m.mu.Lock()
	if m.closed {
		m.mu.Unlock()
		return nil
	}
	m.closed = true
	m.mu.Unlock()
	close(m.stop)
	<-m.raftDone // closes the apply queue
	<-m.applyDone
	close(m.bgStop)
	m.bgDone.Wait()
	m.node.Stop()
	m.releaseWaiters(ErrClosed)
	m.mu.Lock()
	for _, s := range m.subs {
		close(s.ch)
	}
	m.subs = nil
	m.mu.Unlock()
	// A read still open holds a connection, and SQLite keeps its write-ahead log at close
	// while any connection is open, so no clean-stop marker could be written. No read begins
	// once closed is set (Read); wait for those begun to end, and for a log snapshot under way.
	// A reader whose context was cancelled, as the server's are at a stop, ends at once.
	m.snapMu.Lock()
	m.snapMu.Unlock()
	for deadline := time.Now().Add(closeWait); m.readers.Stats().InUse > 0 && time.Now().Before(deadline); {
		time.Sleep(5 * time.Millisecond)
	}
	index, term, err := readApplied(m.db)
	if err != nil {
		return errors.Join(err, m.closeFiles(nil))
	}
	return m.closeFiles(func() error { return m.writeCleanMarker(index, term) })
}

// closeWait bounds how long Close waits for reads still open. Past it Close goes on, and
// writes no clean-stop marker if a read still holds its connection (writeCleanMarker says so).
const closeWait = 5 * time.Second

// closeFiles closes the connections and files. clean, if given, runs once the
// connections and the database's files have closed without error, before the
// log and the directory's lock: Close writes the clean-stop marker there.
func (m *Member) closeFiles(clean func() error) error {
	var errs []error
	for _, db := range []*sql.DB{m.readers, m.db, m.bg} {
		if db != nil {
			errs = append(errs, db.Close())
		}
	}
	// Only now: closing these drops the process's POSIX locks on the files.
	for _, f := range []*os.File{m.shm, m.dbFile} {
		if f != nil {
			errs = append(errs, f.Close())
		}
	}
	if clean != nil && errors.Join(errs...) == nil {
		errs = append(errs, clean())
	}
	if m.log != nil {
		errs = append(errs, m.log.Close())
	}
	if m.lock != nil {
		errs = append(errs, m.lock.Close())
	}
	return errors.Join(errs...)
}

// lockDir keeps a second process out of the member's directory.
// lastStopText is LastStop for Status.
func (m *Member) lastStopText() string {
	if m.lastStop == "" {
		return "clean"
	}
	return "not clean: " + m.lastStop
}

func (m *Member) lockDir() error {
	f, err := os.OpenFile(filepath.Join(m.dir, "LOCK"), os.O_RDWR|os.O_CREATE, 0o644)
	if err != nil {
		return err
	}
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		f.Close()
		return fmt.Errorf("member: %s is in use by another process: %w", m.dir, err)
	}
	m.lock = f
	return nil
}

// fatal ends the process. The member stops here only for its own faults
// (the disk, the file, an entry it cannot read), never for an entry's
// data; the restart replays from the log.
func fatal(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "member: "+format+"\n", args...)
	os.Exit(1)
}

func syncDir(dir string) error {
	d, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer d.Close()
	return d.Sync()
}

func copyFileSynced(src, dst string) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	f, err := os.OpenFile(dst, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o644)
	if err != nil {
		return err
	}
	if _, err := io.Copy(f, in); err != nil {
		f.Close()
		return err
	}
	if err := f.Sync(); err != nil {
		f.Close()
		return err
	}
	return f.Close()
}
