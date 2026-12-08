// Package store is the state store: a single-member etcd-io/raft log persisted
// in raft.db, applied mechanically into state.db. Throwaway spike code.
package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"os"
	"path/filepath"
	"sync"
	"time"

	"go.etcd.io/raft/v3"
	pb "go.etcd.io/raft/v3/raftpb"
	"google.golang.org/protobuf/proto"
	_ "modernc.org/sqlite"
)

// TimeFormat is fixed width, so log times compare as strings.
const TimeFormat = "2006-01-02T15:04:05.000000Z"

// Row is one object write inside a log entry.
type Row struct {
	Op        string          `json:"op"` // insert | update | retire
	ID        string          `json:"id"`
	Tenant    string          `json:"tenant"`
	Kind      string          `json:"kind"`
	Class     string          `json:"class"` // declared | decision
	Name      string          `json:"name"`
	Revision  int             `json:"revision"`
	BelongsTo *string         `json:"belongs_to"`
	Fields    json.RawMessage `json:"fields"`
	Writer    string          `json:"writer"`
	// Round 2: the kind revision the stored shape follows, the kind revision the
	// source wrote in (differs when old-shape input was converted), and a per-row
	// actor (a migration is its own actor while the row keeps its writer).
	KindRev      int    `json:"kind_rev,omitempty"`
	InputKindRev int    `json:"input_kind_rev,omitempty"`
	Actor        string `json:"actor,omitempty"`
	Cause        string `json:"cause,omitempty"`
}

// Ref is one reference from an object field to a named object.
type Ref struct {
	FromID     string  `json:"from_id"`
	Path       string  `json:"path"`
	TargetKind string  `json:"target_kind"`
	TargetName string  `json:"target_name"`
	TargetID   *string `json:"target_id"`
}

// Entry is the JSON carried in raftpb.Entry.Data.
type Entry struct {
	V           int             `json:"v"`
	Proposal    string          `json:"proposal"`
	Type        string          `json:"type"` // seed | changeset | decision
	Tenant      string          `json:"tenant"`
	Actor       string          `json:"actor"`
	RequestID   string          `json:"request_id,omitempty"`
	ContentHash string          `json:"content_hash,omitempty"`
	ChangesetID string          `json:"changeset_id,omitempty"`
	Cause       string          `json:"cause"`
	Rows        []Row           `json:"rows"`
	Refs        []Ref           `json:"refs"`
	ClearRefs   []string        `json:"clear_refs,omitempty"` // from_ids whose refs are replaced
	Result      json.RawMessage `json:"result,omitempty"`
	At          string          `json:"at,omitempty"` // leader's clock at proposal (round 2)
}

type Store struct {
	Dir   string
	DB    *sql.DB // state.db, read by everyone, written only by the apply loop
	raft  *sql.DB
	node  raft.Node
	mem   *raft.MemoryStorage
	mu    sync.Mutex
	wait  map[string]chan uint64
	appMu sync.Mutex
	app   uint64
	bcast chan struct{} // closed and replaced on every apply
}

const stateSchema = `
CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT);
CREATE TABLE IF NOT EXISTS objects(id TEXT PRIMARY KEY, tenant TEXT, kind TEXT, class TEXT, name TEXT,
  revision INTEGER, belongs_to TEXT, fields TEXT, writer TEXT, changeset TEXT,
  log_index INTEGER, retired INTEGER DEFAULT 0, kind_rev INTEGER DEFAULT 0);
CREATE UNIQUE INDEX IF NOT EXISTS objects_name ON objects(tenant, kind, name) WHERE retired = 0 AND class = 'declared';
CREATE TABLE IF NOT EXISTS history(id TEXT, revision INTEGER, tenant TEXT, kind TEXT, class TEXT, name TEXT,
  op TEXT, fields TEXT, writer TEXT, changeset TEXT, actor TEXT, cause TEXT, log_index INTEGER,
  belongs_to TEXT, kind_rev INTEGER DEFAULT 0, input_kind_rev INTEGER DEFAULT 0, at TEXT,
  PRIMARY KEY(id, revision));
CREATE INDEX IF NOT EXISTS history_kind ON history(kind, log_index);
CREATE TABLE IF NOT EXISTS log(idx INTEGER PRIMARY KEY, at TEXT, type TEXT, tenant TEXT, actor TEXT, changeset TEXT, cause TEXT);
CREATE TABLE IF NOT EXISTS refs(from_id TEXT, path TEXT, target_kind TEXT, target_name TEXT, target_id TEXT,
  PRIMARY KEY(from_id, path));
CREATE TABLE IF NOT EXISTS changesets(id TEXT PRIMARY KEY, tenant TEXT, actor TEXT, request_id TEXT,
  content_hash TEXT, result TEXT, log_index INTEGER, UNIQUE(actor, request_id));
`

const raftSchema = `
CREATE TABLE IF NOT EXISTS entries(idx INTEGER PRIMARY KEY, term INTEGER, type INTEGER, data BLOB, raw BLOB);
CREATE TABLE IF NOT EXISTS hardstate(id INTEGER PRIMARY KEY CHECK(id=1), term INTEGER, vote INTEGER, commit_ INTEGER, raw BLOB);
`

func open(path, sync string) (*sql.DB, error) {
	db, err := sql.Open("sqlite", "file:"+path+"?_journal_mode=WAL&_synchronous="+sync+"&_busy_timeout=5000")
	if err != nil {
		return nil, err
	}
	return db, nil
}

// Open opens or creates the store in dir. seed is proposed once on a fresh log.
func Open(dir string, seed func() Entry) (*Store, error) {
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return nil, err
	}
	s := &Store{Dir: dir, wait: map[string]chan uint64{}, bcast: make(chan struct{})}
	var err error
	if s.DB, err = open(filepath.Join(dir, "state.db"), "NORMAL"); err != nil {
		return nil, err
	}
	if _, err = s.DB.Exec(stateSchema); err != nil {
		return nil, fmt.Errorf("state schema: %w", err)
	}
	if s.raft, err = open(filepath.Join(dir, "raft.db"), "FULL"); err != nil {
		return nil, err
	}
	s.raft.SetMaxOpenConns(1)
	if _, err = s.raft.Exec(raftSchema); err != nil {
		return nil, fmt.Errorf("raft schema: %w", err)
	}
	var applied uint64
	var v sql.NullString
	s.DB.QueryRow(`SELECT value FROM meta WHERE key='applied_index'`).Scan(&v)
	if v.Valid {
		fmt.Sscan(v.String, &applied)
	}
	s.app = applied

	s.mem = raft.NewMemoryStorage()
	fresh := true
	var hsRaw []byte
	if err := s.raft.QueryRow(`SELECT raw FROM hardstate WHERE id=1`).Scan(&hsRaw); err == nil {
		fresh = false
		hs := &pb.HardState{}
		if err := proto.Unmarshal(hsRaw, hs); err != nil {
			return nil, err
		}
		rows, err := s.raft.Query(`SELECT raw FROM entries ORDER BY idx`)
		if err != nil {
			return nil, err
		}
		var ents []*pb.Entry
		for rows.Next() {
			var raw []byte
			rows.Scan(&raw)
			e := &pb.Entry{}
			if err := proto.Unmarshal(raw, e); err != nil {
				return nil, err
			}
			ents = append(ents, e)
		}
		rows.Close()
		if err := s.mem.Append(ents); err != nil {
			return nil, err
		}
		if err := s.mem.SetHardState(hs); err != nil {
			return nil, err
		}
		log.Printf("store: restart with %d log entries, commit %d, applied %d", len(ents), hs.GetCommit(), applied)
	}
	cfg := &raft.Config{ID: 1, ElectionTick: 10, HeartbeatTick: 1, Storage: s.mem,
		MaxSizePerMsg: 1 << 20, MaxInflightMsgs: 256,
		Logger: &raft.DefaultLogger{Logger: log.New(io.Discard, "", 0)}}
	if fresh {
		s.node = raft.StartNode(cfg, []raft.Peer{{ID: 1}})
	} else {
		s.node = raft.RestartNode(cfg)
	}
	go s.loop()
	// Wait for leadership.
	deadline := time.Now().Add(5 * time.Second)
	for s.node.Status().RaftState != raft.StateLeader {
		if time.Now().After(deadline) {
			return nil, fmt.Errorf("no leader after 5s")
		}
		s.node.Campaign(context.Background())
		time.Sleep(50 * time.Millisecond)
	}
	var n int
	s.DB.QueryRow(`SELECT count(*) FROM changesets`).Scan(&n)
	var seeded sql.NullString
	s.DB.QueryRow(`SELECT value FROM meta WHERE key='seeded'`).Scan(&seeded)
	if !seeded.Valid {
		if _, err := s.Propose(context.Background(), seed()); err != nil {
			return nil, fmt.Errorf("seed: %w", err)
		}
		log.Printf("store: seed changeset applied")
	} else {
		log.Printf("store: already seeded at %s", seeded.String)
	}
	return s, nil
}

func (s *Store) loop() {
	t := time.NewTicker(50 * time.Millisecond)
	defer t.Stop()
	for {
		select {
		case <-t.C:
			s.node.Tick()
		case rd := <-s.node.Ready():
			if err := s.persist(rd); err != nil {
				log.Fatalf("store: persist: %v", err)
			}
			for _, e := range rd.CommittedEntries {
				if err := s.apply(e); err != nil {
					log.Fatalf("store: apply %d: %v", e.GetIndex(), err)
				}
			}
			s.node.Advance()
		}
	}
}

func (s *Store) persist(rd raft.Ready) error {
	if len(rd.Entries) == 0 && rd.HardState == nil {
		return nil
	}
	tx, err := s.raft.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if len(rd.Entries) > 0 {
		// Discard any persisted entries at or after the first new index.
		if _, err := tx.Exec(`DELETE FROM entries WHERE idx >= ?`, rd.Entries[0].GetIndex()); err != nil {
			return err
		}
		for _, e := range rd.Entries {
			raw, err := proto.Marshal(e)
			if err != nil {
				return err
			}
			if _, err := tx.Exec(`INSERT INTO entries(idx, term, type, data, raw) VALUES(?,?,?,?,?)`,
				e.GetIndex(), e.GetTerm(), int(e.GetType()), e.GetData(), raw); err != nil {
				return err
			}
		}
	}
	if rd.HardState != nil && !raft.IsEmptyHardState(rd.HardState) {
		raw, err := proto.Marshal(rd.HardState)
		if err != nil {
			return err
		}
		if _, err := tx.Exec(`INSERT OR REPLACE INTO hardstate(id, term, vote, commit_, raw) VALUES(1,?,?,?,?)`,
			rd.HardState.GetTerm(), rd.HardState.GetVote(), rd.HardState.GetCommit(), raw); err != nil {
			return err
		}
	}
	if err := tx.Commit(); err != nil {
		return err
	}
	// MemoryStorage after the durable write.
	if rd.HardState != nil && !raft.IsEmptyHardState(rd.HardState) {
		s.mem.SetHardState(rd.HardState)
	}
	if len(rd.Entries) > 0 {
		s.mem.Append(rd.Entries)
	}
	return nil
}

func (s *Store) apply(e *pb.Entry) error {
	idx := e.GetIndex()
	if e.GetType() == pb.EntryConfChange {
		cc := &pb.ConfChange{}
		if err := proto.Unmarshal(e.GetData(), cc); err != nil {
			return err
		}
		s.node.ApplyConfChange(cc)
	}
	if idx <= s.applied() {
		return nil // already in state.db
	}
	tx, err := s.DB.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var ent Entry
	if e.GetType() == pb.EntryNormal && len(e.GetData()) > 0 {
		if err := json.Unmarshal(e.GetData(), &ent); err != nil {
			return fmt.Errorf("decode: %w", err)
		}
		if err := applyEntry(tx, idx, &ent); err != nil {
			// A committed entry must always apply. If its data breaks a constraint the
			// leader should have checked, skip its rows and record that, the same way on
			// every replica, instead of stopping the store for good.
			tx.Rollback()
			log.Printf("store: entry %d not applied, recorded as apply-failed: %v", idx, err)
			if tx, err = s.DB.Begin(); err != nil {
				return err
			}
			defer tx.Rollback()
			if _, err2 := tx.Exec(`INSERT OR REPLACE INTO log(idx, at, type, tenant, actor, changeset, cause) VALUES(?,?,?,?,?,?,?)`,
				idx, ent.At, "apply-failed", ent.Tenant, ent.Actor, ent.ChangesetID, err.Error()); err2 != nil {
				return err2
			}
		}
	}
	if _, err := tx.Exec(`INSERT OR REPLACE INTO meta(key, value) VALUES('applied_index', ?)`, fmt.Sprint(idx)); err != nil {
		return err
	}
	if err := tx.Commit(); err != nil {
		return err
	}
	s.appMu.Lock()
	s.app = idx
	close(s.bcast)
	s.bcast = make(chan struct{})
	s.appMu.Unlock()
	if ent.Proposal != "" {
		s.mu.Lock()
		if ch, ok := s.wait[ent.Proposal]; ok {
			ch <- idx
			delete(s.wait, ent.Proposal)
		}
		s.mu.Unlock()
	}
	return nil
}

func applyEntry(tx *sql.Tx, idx uint64, ent *Entry) error {
	for _, r := range ent.Rows {
		fields := string(r.Fields)
		if fields == "" {
			fields = "{}"
		}
		switch r.Op {
		case "insert":
			if _, err := tx.Exec(`INSERT INTO objects(id, tenant, kind, class, name, revision, belongs_to, fields, writer, changeset, log_index, kind_rev)
				VALUES(?,?,?,?,?,?,?,?,?,?,?,?)`, r.ID, r.Tenant, r.Kind, r.Class, r.Name, r.Revision, r.BelongsTo, fields, r.Writer, ent.ChangesetID, idx, r.KindRev); err != nil {
				return fmt.Errorf("insert %s: %w", r.ID, err)
			}
		case "update":
			if _, err := tx.Exec(`UPDATE objects SET revision=?, fields=?, writer=?, changeset=?, log_index=?, kind_rev=? WHERE id=?`,
				r.Revision, fields, r.Writer, ent.ChangesetID, idx, r.KindRev, r.ID); err != nil {
				return err
			}
		case "retire":
			if _, err := tx.Exec(`UPDATE objects SET revision=?, retired=1, writer=?, changeset=?, log_index=? WHERE id=?`,
				r.Revision, r.Writer, ent.ChangesetID, idx, r.ID); err != nil {
				return err
			}
			if _, err := tx.Exec(`DELETE FROM refs WHERE from_id=?`, r.ID); err != nil {
				return err
			}
		}
		actor, cause := ent.Actor, ent.Cause
		if r.Actor != "" {
			actor = r.Actor
		}
		if r.Cause != "" {
			cause = r.Cause
		}
		ikr := r.InputKindRev
		if ikr == 0 {
			ikr = r.KindRev
		}
		if _, err := tx.Exec(`INSERT OR REPLACE INTO history(id, revision, tenant, kind, class, name, op, fields, writer, changeset, actor, cause, log_index, belongs_to, kind_rev, input_kind_rev, at)
			VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`, r.ID, r.Revision, r.Tenant, r.Kind, r.Class, r.Name, r.Op, fields, r.Writer, ent.ChangesetID, actor, cause, idx, r.BelongsTo, r.KindRev, ikr, ent.At); err != nil {
			return err
		}
	}
	for _, id := range ent.ClearRefs {
		if _, err := tx.Exec(`DELETE FROM refs WHERE from_id=?`, id); err != nil {
			return err
		}
	}
	for _, f := range ent.Refs {
		if _, err := tx.Exec(`INSERT OR REPLACE INTO refs(from_id, path, target_kind, target_name, target_id) VALUES(?,?,?,?,?)`,
			f.FromID, f.Path, f.TargetKind, f.TargetName, f.TargetID); err != nil {
			return err
		}
	}
	// A new object may resolve references that were waiting for its name.
	for _, r := range ent.Rows {
		if r.Op == "insert" && r.Class == "declared" {
			if _, err := tx.Exec(`UPDATE refs SET target_id=? WHERE target_id IS NULL AND target_kind=? AND target_name=?
				AND from_id IN (SELECT id FROM objects WHERE tenant=?)`, r.ID, r.Kind, r.Name, r.Tenant); err != nil {
				return err
			}
		}
	}
	if _, err := tx.Exec(`INSERT OR REPLACE INTO log(idx, at, type, tenant, actor, changeset, cause) VALUES(?,?,?,?,?,?,?)`,
		idx, ent.At, ent.Type, ent.Tenant, ent.Actor, ent.ChangesetID, ent.Cause); err != nil {
		return err
	}
	if ent.ChangesetID != "" && (ent.Type == "changeset" || ent.Type == "seed") {
		if _, err := tx.Exec(`INSERT OR IGNORE INTO changesets(id, tenant, actor, request_id, content_hash, result, log_index) VALUES(?,?,?,?,?,?,?)`,
			ent.ChangesetID, ent.Tenant, ent.Actor, ent.RequestID, ent.ContentHash, string(ent.Result), idx); err != nil {
			return err
		}
	}
	if ent.Type == "seed" {
		if _, err := tx.Exec(`INSERT OR REPLACE INTO meta(key, value) VALUES('seeded', ?)`, fmt.Sprint(idx)); err != nil {
			return err
		}
	}
	return nil
}

func (s *Store) applied() uint64 {
	s.appMu.Lock()
	defer s.appMu.Unlock()
	return s.app
}

// Applied returns the applied index and a channel closed at the next apply.
func (s *Store) Applied() (uint64, <-chan struct{}) {
	s.appMu.Lock()
	defer s.appMu.Unlock()
	return s.app, s.bcast
}

// Propose appends an entry to the log and waits until it is applied to state.db.
func (s *Store) Propose(ctx context.Context, e Entry) (uint64, error) {
	e.V = 1
	if e.At == "" {
		e.At = time.Now().UTC().Format(TimeFormat)
	}
	if e.Proposal == "" {
		e.Proposal = "p_" + RandHex(4)
	}
	data, err := json.Marshal(e)
	if err != nil {
		return 0, err
	}
	ch := make(chan uint64, 1)
	s.mu.Lock()
	s.wait[e.Proposal] = ch
	s.mu.Unlock()
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	if err := s.node.Propose(ctx, data); err != nil {
		return 0, err
	}
	select {
	case idx := <-ch:
		var typ, cause string
		s.DB.QueryRow(`SELECT type, cause FROM log WHERE idx=?`, idx).Scan(&typ, &cause)
		if typ == "apply-failed" {
			return idx, fmt.Errorf("entry %d committed but not applied: %s", idx, cause)
		}
		return idx, nil
	case <-ctx.Done():
		s.mu.Lock()
		delete(s.wait, e.Proposal)
		s.mu.Unlock()
		return 0, fmt.Errorf("proposal %s not applied: %w", e.Proposal, ctx.Err())
	}
}
