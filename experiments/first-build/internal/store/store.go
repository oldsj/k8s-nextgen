// Package store is the narrow store interface over one member: commit, snapshot reads with a
// budget, subscriptions, history and as-of reads. It holds the applier, the generated SQL and
// the bootstrap's tables. No SQLite type, SQL string or member type crosses its interface, and
// it is the only importer of member and of the SQLite package (except cmd/kvmember).
//
// What is SQLite's own. The interface is meant to outlive the engine; these parts do not,
// and a second engine replaces or drops them:
//   - Status.Engine: the write-ahead log and checkpoint figures, the database syncs, the
//     pragmas, and the count of schema objects.
//   - View.SchemaObjects and SchemaObjectsFor: the schema-object count admission caps.
//   - CheckFile: the start-up page check.
//   - Checkpoints and DefaultCheckpoints: the checkpoint policy.
//   - Options.Member: the member's settings, which hold the policy and the database checks.
//   - The field caps, kinds.EngineMaxFields and kinds.EngineMaxFieldID.
//
// Everything else is the engine-free contract that `nextgen debug conformance` checks: the
// three verdicts, decided from data read in the entry's transaction; replay and rebuild to
// the same digest; gap-free subscription; history and as-of; and times that never decrease.
package store

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/release"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/runclock"
	"github.com/oldsj/k8s-nextgen/internal/store/member"
)

type Store interface {
	// Commit proposes one entry and returns once it applied, with its log index. Failed is set
	// if the apply loop rolled it back, which admission makes unreachable. ctx bounds the wait:
	// an error other than a failed entry leaves the entry's fate unknown.
	Commit(ctx context.Context, e *entry.Entry) (Committed, error)
	// Read opens a snapshot at the latest applied index. Every call on the View counts against b.
	// It waits at most ReadWait for one of its counter's readers (readers.go), and fails at
	// once with ErrNestedRead on a goroutine that already holds a view (readcheck.go).
	Read(ctx context.Context, b Budget) (View, error)
	// Subscribe streams changes after from, in log order. ErrCompacted if from is before the
	// log's first entry.
	Subscribe(ctx context.Context, from rev.Index, f Filter) (<-chan Change, error)
	// History and as-of reads are on the View only, so a holder of a view never needs a
	// second reader connection for them (readcheck.go).
	Snapshot(ctx context.Context) (rev.Index, error) // a log snapshot, as stage 1a's
	// Chain is the log's hash chain at index i, in hex (entry format 2). ErrCompacted if the
	// log no longer holds it: below its newest snapshot.
	Chain(i rev.Index) (string, error)
	Status() Status
	// RunningNow is a running time, in ms, that the next entry's stamp is not below
	// (budget.go): admission refills a write budget's level to it.
	RunningNow() int64
	Close() error
}

type Options struct {
	Member member.Options
	// ServerReaders and APIReaders split one pool of reader connections (readers.go):
	// DefaultServerReaders and DefaultAPIReaders, 4 each, when zero.
	ServerReaders, APIReaders int
	// Clock gives entries their running time: the cluster's running time, which leaves out
	// pauses and continues from the last entry. Without one, the process's own time is used.
	Clock Clock
}

// Clock is the running clock as the store uses it (runclock.Clock).
type Clock interface {
	Cluster() runclock.Running
	SetBase(last runclock.Running)
}

type Committed struct {
	Index  rev.Index
	Result json.RawMessage // the request's stored reply, if the entry carried one
	Failed string
}

// Budget bounds one read: rows returned and time. The time is also the reader's age cap.
type Budget struct {
	Rows int
	Time time.Duration
}

var DefaultBudget = Budget{Rows: 10000, Time: 2 * time.Second}

// ScanBudget is for the server's own reads that walk the whole store: start-up, the
// controllers, the session's assignment build, the secrets service's checks and admission.
// DefaultBudget protects the server from a person's ordinary read; held to it, a walk over
// every tenant fails once the store holds about 3,000 tenants, and a server that fails a
// walk at start never starts again. Its rows are far above what the tenant budget
// (admission's TenantBudget, 20,000 by default) lets a store hold, so a walk is bounded by
// that, and its time catches a walk that has gone wrong.
var ScanBudget = Budget{Rows: 10_000_000, Time: 60 * time.Second}

var (
	ErrBudget    = errors.New("store: the read passed its budget")
	ErrCompacted = errors.New("store: the index is before the log's first entry")
	ErrNotFound  = errors.New("store: not found")
	ErrHalted    = errors.New("store: the member halted")
)

type State int

const (
	Live     State = 0
	Retiring State = 1
	Retired  State = 2 // the tombstone: kept as long as the object's history
)

// CheckFile is the member's start-up page check, for measuring it (nextgen debug dbcheck).
var CheckFile = member.CheckFile

// ReadFile opens a member's database read-only, for an offline check that never writes
// (nextgen debug budgets). Only this package imports member (plans/stage1b.md, "Package
// layout"), so a command reaches it through here.
var ReadFile = member.ReadFile

// FileReader is what ReadFile returns.
type FileReader = member.FileReader

func (s State) String() string {
	switch s {
	case Retiring:
		return "retiring"
	case Retired:
		return "retired"
	}
	return "live"
}

type Object struct {
	ID, Tenant, Kind, KindRev ident.ID
	Name                      string
	Rev                       rev.Revision
	Index                     rev.Index     // log index that wrote this revision
	Writer                    ident.ID      // the writer's actor identity; View.ActorName shows it
	Source                    *entry.Source // where the declaration was read from, if the client said
	Changeset                 ident.ID      // zero for the bootstrap
	State                     State
	Fields                    map[kinds.FieldID]kinds.Value
}

// Change is one row an applied entry wrote. For an update, Fields holds the changed fields only.
type Change struct {
	Index  rev.Index
	Op     entry.Op
	Object Object
}

type Filter struct{ Kind, Tenant ident.ID } // zero matches all

// Status is the store's figures. Figures holds every figure for display, in order.
type Status struct {
	Generation     rev.Gen // 0 before the bootstrap
	BootstrapIndex uint64
	Applied        rev.Index
	Last           uint64
	FailedEntries  int
	FailedBy       map[string]int // failed entries by verdict
	ClusterVersion int
	Term           uint64 // the Raft term the member leads in, from its saved state
	Decisions      int
	Engine         EngineStatus // SQLite's own figures
	Figures        []Figure
}

// EngineStatus is the figures that belong to SQLite, not to the store's contract.
type EngineStatus struct {
	SchemaObjects                   int
	WALFrames, WALPeak, WALRestarts int64
	CheckpointsBackground, CheckpointsApplyLoop,
	CheckpointsRestart, CheckpointsBackstop int64
	DBSyncs int64
	Pragmas string
}

type Figure struct {
	Name  string
	Value any
}

// CrashPoints are the crash points this package and its member declare.
var CrashPoints = append([]string{"apply-rows", "apply-move"}, member.CrashPoints...)

type store struct {
	m           *member.Member
	server, api *readers // the two counters over the member's reader pool (readers.go)

	mu   sync.Mutex
	krs  map[ident.ID]kinds.KindRev // kind revisions are immutable: cached once read
	seed *seedInfo
	gen  rev.Gen
	// refHist is set once the applier has seen the reference history's tables committed
	// (applier.refHistory). Only the applier touches it.
	refHist bool
	// usage is set once the applier has seen the usage tables committed (applier.charge).
	usage bool
	// budgets is set once the applier has seen the budget tables committed (applier.levels).
	budgets bool

	// The commit and running times (entry format 2). start is when this process opened the
	// store; base is the running time of the last entry applied before the first stamp.
	start                   time.Time
	stamped                 bool
	clock                   Clock // Options.Clock
	base                    int64
	lastTime, lastRunning   int64 // the last stamped or applied entry's
	appliedTime, appliedRun int64 // the last applied entry's, as the applier saw it
}

// seedInfo is what every read needs from the seed: the root tenant and five of the seed's kind
// objects. It holds kind objects, not kind revisions: a finalize entry gives a seed kind a new
// revision, and a kind object never changes, so nothing here goes stale. A view resolves a
// kind object to its current revision at the view's own index (view.currentRev).
type seedInfo struct {
	root                              ident.ID
	kindKind, tenantKind, outcomeKind ident.ID
	actorKind, grantKind              ident.ID
	gen                               rev.Gen
}

// Open opens the member in dir with the store's applier. It returns once the member leads; the
// caller (admission) waits for the log to be applied and writes the seed.
func Open(dir string, o Options) (Store, error) {
	sr, ar := cmp.Or(o.ServerReaders, DefaultServerReaders), cmp.Or(o.APIReaders, DefaultAPIReaders)
	s := &store{krs: map[ident.ID]kinds.KindRev{}, start: time.Now(), clock: o.Clock,
		server: newReaders("server", sr), api: newReaders("API", ar)}
	mo := o.Member
	mo.Readers = sr + ar
	cv, err := refuseNewer(dir)
	if err != nil {
		return nil, err
	}
	if cv == 0 || cv >= FirstStamped {
		mo.Stamp = cmp.Or(mo.Stamp, int64(release.Version))
		mo.SameRelease = cv == 0 || cv == release.Version
	}
	m, err := member.Open(dir, &applier{s: s}, mo)
	if err != nil {
		return nil, err
	}
	s.m = m
	return &handle{store: s, r: s.server}, nil
}

func (s *store) Close() error { return s.m.Close() }

func (s *store) Commit(ctx context.Context, e *entry.Entry) (Committed, error) {
	r, err := s.m.ProposeFunc(ctx, func() ([]byte, error) {
		s.stamp(e)
		return entry.Encode(e)
	})
	if err != nil {
		return Committed{}, err
	}
	return Committed{Index: rev.Index{Gen: e.Gen, I: r.Index}, Result: r.Result, Failed: r.Failed}, nil
}

// stamp gives e its commit time and running time, in log order (it runs under the member's
// propose lock). The commit time is the wall clock in ms, never below the last entry's. The
// running time is the cluster's running clock (Options.Clock), based at this process's first
// stamp on the last entry's, and never below the last entry's.
func (s *store) stamp(e *entry.Entry) {
	s.mu.Lock()
	first := !s.stamped
	s.mu.Unlock()
	var lt, lr int64
	var lerr error
	if first {
		lt, lr, lerr = s.lastLogged() // outside s.mu: the applier takes it
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if first && !s.stamped {
		s.stamped = true
		t, r := s.appliedTime, s.appliedRun
		if lerr == nil && lr >= r {
			t, r = lt, lr
		}
		s.base = r - time.Since(s.start).Milliseconds()
		s.lastTime, s.lastRunning = max(s.lastTime, t), max(s.lastRunning, r)
		if s.clock != nil {
			s.clock.SetBase(runclock.Running(time.Duration(r) * time.Millisecond))
		}
	}
	e.Time = max(time.Now().UnixMilli(), s.lastTime)
	run := s.base + time.Since(s.start).Milliseconds()
	if s.clock != nil {
		run = time.Duration(s.clock.Cluster()).Milliseconds()
	}
	e.Running = max(run, s.lastRunning)
	s.lastTime, s.lastRunning = e.Time, e.Running
}

// noteApplied records the times of an entry the applier wrote.
func (s *store) noteApplied(t, r int64) {
	s.mu.Lock()
	s.appliedTime, s.appliedRun = max(s.appliedTime, t), max(s.appliedRun, r)
	s.mu.Unlock()
}

// lastLogged reads the last applied entry's times from store_log; zeros before the bootstrap.
func (s *store) lastLogged() (t, r int64, err error) {
	rd, done, err := s.readTx(context.Background(), 5*time.Second, s.server)
	if err != nil {
		return 0, 0, err
	}
	defer done()
	var n int
	if err := rd.QueryRow(`SELECT count(*) FROM sqlite_schema WHERE name = 'store_log'`).Scan(&n); err != nil || n == 0 {
		return 0, 0, err
	}
	err = rd.QueryRow(`SELECT time, running FROM store_log ORDER BY idx DESC LIMIT 1`).Scan(&t, &r)
	if errors.Is(err, member.ErrNoRows) {
		err = nil
	}
	return t, r, err
}

func (s *store) Snapshot(ctx context.Context) (rev.Index, error) {
	i, err := s.m.Snapshot()
	return rev.Index{Gen: s.generation(), I: i}, err
}

func (s *store) Chain(i rev.Index) (string, error) {
	c, err := s.m.Chain(i.I)
	if errors.Is(err, member.ErrCompacted) {
		return "", ErrCompacted
	}
	return c, err
}

func (s *store) generation() rev.Gen {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.gen == 0 {
		return rev.First
	}
	return s.gen
}

// kindRev returns a kind revision from the cache, or reads it with q.
func (s *store) kindRev(q querier, id ident.ID) (kinds.KindRev, error) {
	s.mu.Lock()
	kr, ok := s.krs[id]
	s.mu.Unlock()
	if ok {
		return kr, nil
	}
	var def string
	if err := q.QueryRow(`SELECT def FROM store_kind_revs WHERE id = ?`, id[:]).Scan(&def); err != nil {
		if errors.Is(err, member.ErrNoRows) {
			return kinds.KindRev{}, fmt.Errorf("kind revision %s: %w", id, ErrNotFound)
		}
		return kinds.KindRev{}, err
	}
	// Strict: a stored definition with a field this release does not know is an error.
	d := json.NewDecoder(strings.NewReader(def))
	d.DisallowUnknownFields()
	if err := d.Decode(&kr); err != nil {
		return kinds.KindRev{}, fmt.Errorf("kind revision %s: %w", id, err)
	}
	s.mu.Lock()
	s.krs[id] = kr
	s.mu.Unlock()
	return kr, nil
}

// maxExtends bounds a walk along an extends chain: one step per finalize entry that changed
// the kind. A longer chain means a corrupt store.
const maxExtends = 100_000

// tableRoot is the first revision of kr's extends chain: the revision whose tables hold kr's
// rows (plans/stage3.md, decision 2). Every statement that names a kind's table goes through it.
func (s *store) tableRoot(q querier, kr kinds.KindRev) (ident.ID, error) {
	return rootOf(kr, func(id ident.ID) (kinds.KindRev, error) { return s.kindRev(q, id) })
}

func rootOf(kr kinds.KindRev, get func(ident.ID) (kinds.KindRev, error)) (ident.ID, error) {
	for i := 0; !kr.Extends.IsZero(); i++ {
		if i >= maxExtends {
			return ident.ID{}, fmt.Errorf("kind revision %s: its extends chain is longer than %d", kr.ID, maxExtends)
		}
		p, err := get(kr.Extends)
		if err != nil {
			return ident.ID{}, fmt.Errorf("kind revision %s extends %s: %w", kr.ID, kr.Extends, err)
		}
		kr = p
	}
	return kr.ID, nil
}

// querier is what the applier's transaction and a read transaction share.
type querier interface {
	QueryRow(q string, args ...any) member.Row
}

// seedInfo reads, once, what the seed fixed. It is nil before the bootstrap.
func (s *store) seedInfo(q querier) (*seedInfo, error) {
	s.mu.Lock()
	si := s.seed
	s.mu.Unlock()
	if si != nil {
		return si, nil
	}
	var n int
	if err := q.QueryRow(`SELECT count(*) FROM sqlite_schema WHERE name = 'store_info'`).Scan(&n); err != nil || n == 0 {
		return nil, err
	}
	si = &seedInfo{}
	var root []byte
	var gen int64
	if err := q.QueryRow(`SELECT generation, root FROM store_info WHERE id = 1`).Scan(&gen, &root); err != nil {
		return nil, err
	}
	si.gen = rev.Gen(gen)
	copy(si.root[:], root)
	for name, dst := range map[string]*ident.ID{"kind": &si.kindKind, "tenant": &si.tenantKind, "outcome": &si.outcomeKind,
		"actor": &si.actorKind, "grant": &si.grantKind} {
		var id []byte
		if err := q.QueryRow(`SELECT kind FROM store_kind_revs WHERE tenant = ? AND name = ? ORDER BY n DESC LIMIT 1`, root, name).Scan(&id); err != nil {
			return nil, fmt.Errorf("the seed's kind %s: %w", name, err)
		}
		copy(dst[:], id)
	}
	s.mu.Lock()
	s.seed, s.gen = si, si.gen
	s.mu.Unlock()
	return si, nil
}

// readTx opens a short read of the store's own, for at most d once a reader is held, under
// the same rules as Read: one reader from p, and never on a goroutine that holds a view.
func (s *store) readTx(ctx context.Context, d time.Duration, p *readers) (*member.ReadTx, func(), error) {
	held, err := noteRead()
	if err != nil {
		return nil, nil, err
	}
	release, err := p.take(ctx, held)
	if err != nil {
		forgetRead(held)
		return nil, nil, err
	}
	ctx, cancel := context.WithTimeout(ctx, d)
	r, err := s.m.Read(ctx)
	if err != nil {
		cancel()
		release()
		forgetRead(held)
		return nil, nil, err
	}
	return r, func() {
		r.Close()
		cancel()
		release()
		forgetRead(held)
	}, nil
}

// status is Status, read with one of p's readers. A read it cannot open (every reader busy,
// or a nested read) leaves the store's own figures at zero and the member's in place.
func (s *store) status(p *readers) Status {
	ms := s.m.Status()
	st := Status{Last: ms.LastIndex, Term: ms.Term}
	st.Applied = rev.Index{Gen: s.generation(), I: ms.Applied}
	if r, done, err := s.readTx(context.Background(), 2*time.Second, p); err == nil {
		if si, err := s.seedInfo(r); err == nil && si != nil {
			st.Generation = si.gen
			r.QueryRow(`SELECT bootstrap_index FROM store_info WHERE id = 1`).Scan(&st.BootstrapIndex)
		}
		r.QueryRow(`SELECT count(*) FROM sqlite_schema`).Scan(&st.Engine.SchemaObjects)
		r.QueryRow(`SELECT count(*) FROM store_failed_entries`).Scan(&st.FailedEntries)
		st.FailedBy = map[string]int{}
		for _, v := range Verdicts {
			var n int
			r.QueryRow(`SELECT count(*) FROM store_failed_entries WHERE reason LIKE ?`, v+":%").Scan(&n)
			st.FailedBy[v] = n
		}
		if st.Generation != 0 {
			r.QueryRow(`SELECT cluster_version FROM store_info WHERE id = 1`).Scan(&st.ClusterVersion)
		}
		if st.Generation != 0 {
			r.QueryRow(`SELECT count(*) FROM store_decisions`).Scan(&st.Decisions)
		}
		done()
	}
	add := func(n string, v any) { st.Figures = append(st.Figures, Figure{n, v}) }
	add("member", ms.ID)
	add("leader", ms.Leader)
	add("term", ms.Term)
	add("voters", fmt.Sprint(ms.Voters))
	add("generation", st.Generation)
	add("applied", ms.Applied)
	add("commit", ms.Commit)
	add("first", ms.FirstIndex)
	add("last", ms.LastIndex)
	add("snapshot", ms.Snapshot)
	add("log_kept_first", ms.LogKeptFirst)
	if ms.LogHistory != "" {
		add("log_history", ms.LogHistory)
	}
	add("rebuilt_from", ms.RebuiltFrom)
	add("db_check", ms.DBCheck)
	add("last_stop", ms.LastStop)
	add("db_check_ms", float64(ms.DBCheckTime.Microseconds())/1000)
	if ms.DBDamage != "" {
		add("db_damage", ms.DBDamage)
	}
	add("bootstrap_index", st.BootstrapIndex)
	add("payload_format", entry.Format)
	e := &st.Engine
	e.WALFrames, e.WALPeak, e.WALRestarts = ms.WALFrames, ms.WALPeak, ms.WALRestarts
	e.CheckpointsBackground, e.CheckpointsApplyLoop = ms.CheckpointsBackground, ms.CheckpointsApplyLoop
	e.CheckpointsRestart, e.CheckpointsBackstop = ms.CheckpointsRestart, ms.CheckpointsBackstop
	e.DBSyncs, e.Pragmas = ms.DBSyncs, ms.Pragmas
	add("schema_objects", e.SchemaObjects)
	add("failed_entries", st.FailedEntries)
	for _, v := range Verdicts {
		add("failed_"+v, st.FailedBy[v])
	}
	add("cluster_version", st.ClusterVersion)
	s.mu.Lock()
	lead := s.lastTime - time.Now().UnixMilli()
	s.mu.Unlock()
	add("commit_lead_ms", max(lead, 0))
	add("decisions", st.Decisions)
	add("wal_frames", e.WALFrames)
	add("wal_peak", e.WALPeak)
	add("wal_restarts", e.WALRestarts)
	add("checkpoints_background", e.CheckpointsBackground)
	add("checkpoints_apply_loop", e.CheckpointsApplyLoop)
	add("checkpoints_restart", e.CheckpointsRestart)
	add("checkpoints_backstop", e.CheckpointsBackstop)
	add("db_syncs", e.DBSyncs)
	st.Figures = append(st.Figures, sizeFigures(s.m)...)
	add("log_sync", ms.LogSync)
	add("pragmas", e.Pragmas)
	return st
}

// Checkpoints is the member's checkpoint policy, so callers set it without importing member.
type Checkpoints = member.Checkpoints

// DefaultCheckpoints is the member's default policy: a background step per 1 MiB or second,
// woken by each commit with a 1 s fallback, the database synced after each, a restart past
// 16 MiB and the backstop past 64 MiB.
func DefaultCheckpoints() Checkpoints { return member.DefaultCheckpoints() }
