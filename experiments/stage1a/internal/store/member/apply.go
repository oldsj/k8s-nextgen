package member

import (
	"database/sql"
	"fmt"
	"os"
	"time"

	"go.etcd.io/raft/v3"
	"go.etcd.io/raft/v3/raftpb"
	"google.golang.org/protobuf/proto"

	"github.com/oldsj/k8s-nextgen/internal/crashpoint"
	"github.com/oldsj/k8s-nextgen/internal/store/internal/sqlite"
)

const (
	batchEntries = 1000
	batchBytes   = 8 << 20
)

// raftLoop ticks the Raft node and handles each Ready.
func (m *Member) raftLoop() {
	defer close(m.raftDone)
	defer close(m.applyq)
	t := time.NewTicker(100 * time.Millisecond)
	defer t.Stop()
	for {
		select {
		case <-m.stop:
			return
		case <-t.C:
			m.node.Tick()
		case rd := <-m.node.Ready():
			m.handleReady(rd)
		}
	}
}

func (m *Member) handleReady(rd raft.Ready) {
	if rd.SoftState != nil {
		leader := rd.SoftState.Lead == memberID && rd.SoftState.RaftState == raft.StateLeader
		m.mu.Lock()
		lost := m.leader && !leader
		m.leader = leader
		m.mu.Unlock()
		if lost {
			m.releaseWaiters(ErrLeaderChanged)
		}
	}
	if !raft.IsEmptySnap(rd.Snapshot) {
		fatal("installing a leader's snapshot needs a second member")
	}

	// Committed entries already synced to this member's log apply while
	// this save runs. The rest wait for it: raft hands back committed
	// entries that are not yet stable (the bootstrap entry is one), and
	// the database must never run ahead of this member's own log.
	ce := rd.CommittedEntries
	_, synced := m.log.Durable()
	split := 0
	for split < len(ce) && ce[split].GetIndex() <= synced {
		split++
	}
	var handed []*group
	if split > 0 {
		handed = append(handed, m.hand(ce[:split]))
	}
	leader := m.isLeader()
	if leader {
		m.send(rd.Messages) // before the save: Raft thesis 10.2.1
	}
	if err := m.log.Save(rd.HardState, rd.Entries, rd.MustSync); err != nil {
		fatal("saving to the raft log: %v", err)
	}
	if len(rd.Entries) > 0 {
		crashpoint.Hit("log-synced")
	}
	if split < len(ce) {
		handed = append(handed, m.hand(ce[split:]))
	}
	if !leader {
		m.send(rd.Messages)
	}
	// As etcd does, a voter change is applied before raft goes on.
	for _, e := range ce {
		if isConfChange(e) {
			for _, g := range handed {
				<-g.done
			}
			break
		}
	}
	m.node.Advance()
}

func (m *Member) hand(ents []*raftpb.Entry) *group {
	g := &group{ents: ents, done: make(chan struct{})}
	m.applyq <- g
	return g
}

// send would pass messages to the other members. There are none yet.
func (m *Member) send(msgs []*raftpb.Message) {
	for _, msg := range msgs {
		fatal("no transport: raft sent %v to member %d", msg.GetType(), msg.GetTo())
	}
}

// applyLoop applies committed entries in batches. It is the only writer
// to the database.
func (m *Member) applyLoop() {
	defer close(m.applyDone)
	for g := range m.applyq {
		groups := []*group{g}
		n := len(g.ents)
	gather:
		for n < batchEntries {
			select {
			case more, ok := <-m.applyq:
				if !ok {
					break gather
				}
				groups = append(groups, more)
				n += len(more.ents)
			default:
				break gather
			}
		}
		var ents []*raftpb.Entry
		for _, g := range groups {
			ents = append(ents, g.ents...)
		}
		for len(ents) > 0 {
			k, size := 0, 0
			for k < len(ents) && k < batchEntries && (k == 0 || size+len(ents[k].GetData()) <= batchBytes) {
				size += len(ents[k].GetData())
				k++
			}
			m.applyBatch(ents[:k])
			ents = ents[k:]
		}
		for _, g := range groups {
			close(g.done)
		}
	}
}

// waiting is a proposer's reply, sent once its batch commits.
type waiting struct {
	id    [16]byte
	reply Reply
}

// applyBatch applies entries in one transaction, with the applied index
// written in the same transaction.
func (m *Member) applyBatch(ents []*raftpb.Entry) {
	// Entries the database already holds write nothing, but raft must
	// still see every voter change it replays.
	applied := m.applied.Load()
	for len(ents) > 0 && ents[0].GetIndex() <= applied {
		if isConfChange(ents[0]) {
			m.applyConfChange(ents[0])
		}
		ents = ents[1:]
	}
	if len(ents) == 0 {
		return
	}

	crashpoint.Hit("apply-before")
	tx, err := m.db.Begin() // BEGIN IMMEDIATE
	if err != nil {
		fatal("begin: %v", err)
	}
	var replies []waiting
	out := make([]Entry, 0, len(ents))
	for i, e := range ents {
		if i == len(ents)/2 {
			crashpoint.Hit("apply-mid")
		}
		idx := e.GetIndex()
		switch {
		case isConfChange(e):
			cs := m.applyConfChange(e)
			b, err := proto.Marshal(cs)
			if err == nil {
				_, err = tx.Exec(`UPDATE store_meta SET conf_state = ? WHERE id = 1`, b)
			}
			if err != nil {
				tx.Rollback()
				fatal("entry %d: writing the voters: %v", idx, err)
			}
			out = append(out, Entry{Index: idx, Internal: true})
		case len(e.GetData()) == 0:
			out = append(out, Entry{Index: idx, Internal: true}) // a new leader's empty entry
		case e.GetData()[0] != envelopeVersion:
			tx.Rollback()
			fatal("halt: entry %d has envelope version %d, which this release does not read", idx, e.GetData()[0])
		case len(e.GetData()) < envelopeSize:
			reason := "envelope shorter than its header"
			m.recordFailed(tx, idx, reason)
			out = append(out, Entry{Index: idx, Failed: reason})
		default:
			data := e.GetData()
			payload := data[envelopeSize:]
			result, reason := m.applyOne(tx, idx, payload)
			out = append(out, Entry{Index: idx, Payload: payload, Failed: reason})
			replies = append(replies, waiting{[16]byte(data[1:envelopeSize]), Reply{Index: idx, Result: result, Failed: reason}})
		}
	}
	last := ents[len(ents)-1]
	if _, err := tx.Exec(`UPDATE store_meta SET applied_index = ?, applied_term = ? WHERE id = 1`, last.GetIndex(), last.GetTerm()); err != nil {
		tx.Rollback()
		fatal("entry %d: writing the applied index: %v", last.GetIndex(), err)
	}
	// Automatic checkpoints are off, so none runs inside this commit.
	if err := tx.Commit(); err != nil {
		fatal("entries %d..%d: commit: %v", ents[0].GetIndex(), last.GetIndex(), err)
	}

	m.publish(last.GetIndex(), out)
	crashpoint.Hit("apply-after")
	m.mu.Lock()
	for _, w := range replies {
		if ch, ok := m.waiters[w.id]; ok {
			ch <- answer{reply: w.reply}
			delete(m.waiters, w.id)
		}
	}
	m.mu.Unlock()

	m.checkpointAfterCommit()
	if last.GetIndex()-m.lastSnap.Load() >= m.opts.SnapshotEvery {
		select {
		case m.snapWake <- struct{}{}:
		default:
		}
	}
}

// applyOne runs the applier on one entry inside a savepoint. An error or a
// panic rolls the entry's writes back and records it as failed. A fault of
// the storage ends the process; the restart replays the batch.
func (m *Member) applyOne(tx *sql.Tx, idx uint64, payload []byte) (result []byte, failed string) {
	if _, err := tx.Exec(`SAVEPOINT e`); err != nil {
		tx.Rollback()
		fatal("entry %d: savepoint: %v", idx, err)
	}
	t := &txn{tx: tx, live: true}
	result, failed = call(m.applier, t, idx, payload)
	t.end()
	if t.fault != nil {
		tx.Rollback()
		fatal("entry %d: storage fault: %v", idx, t.fault)
	}
	if failed == "" {
		if _, err := tx.Exec(`RELEASE e`); err != nil {
			tx.Rollback()
			fatal("entry %d: release: %v", idx, err)
		}
		return result, ""
	}
	if _, err := tx.Exec(`ROLLBACK TO e`); err != nil {
		tx.Rollback()
		fatal("entry %d: rollback to savepoint: %v", idx, err)
	}
	if _, err := tx.Exec(`RELEASE e`); err != nil {
		tx.Rollback()
		fatal("entry %d: release: %v", idx, err)
	}
	m.recordFailed(tx, idx, failed)
	return nil, failed
}

func call(a Applier, t *txn, idx uint64, payload []byte) (result []byte, failed string) {
	defer func() {
		if r := recover(); r != nil {
			result, failed = nil, fmt.Sprintf("panic: %v", r)
		}
	}()
	result, err := a.Apply(t, idx, payload)
	if err != nil {
		return nil, err.Error()
	}
	return result, ""
}

func (m *Member) recordFailed(tx *sql.Tx, idx uint64, reason string) {
	if _, err := tx.Exec(`INSERT INTO store_failed_entries (idx, reason) VALUES (?, ?)`, idx, reason); err != nil {
		tx.Rollback()
		fatal("entry %d: recording it as failed: %v", idx, err)
	}
}

func isConfChange(e *raftpb.Entry) bool {
	return e.GetType() == raftpb.EntryConfChange || e.GetType() == raftpb.EntryConfChangeV2
}

// applyConfChange passes a voter change to raft and returns the voters
// after it.
func (m *Member) applyConfChange(e *raftpb.Entry) *raftpb.ConfState {
	var cc raftpb.ConfChangeI
	if e.GetType() == raftpb.EntryConfChange {
		c := &raftpb.ConfChange{}
		if err := proto.Unmarshal(e.GetData(), c); err != nil {
			fatal("halt: entry %d: voter change: %v", e.GetIndex(), err)
		}
		cc = c
	} else {
		c := &raftpb.ConfChangeV2{}
		if err := proto.Unmarshal(e.GetData(), c); err != nil {
			fatal("halt: entry %d: voter change: %v", e.GetIndex(), err)
		}
		cc = c
	}
	return m.node.ApplyConfChange(cc)
}

// checkpointAfterCommit counts the write-ahead log's frames, which the
// NOOP mode does without copying, and runs a PASSIVE checkpoint here,
// between transactions, if the policy says so.
func (m *Member) checkpointAfterCommit() {
	var busy, frames, done int64
	if err := m.db.QueryRow(`PRAGMA wal_checkpoint(NOOP)`).Scan(&busy, &frames, &done); err != nil {
		checkpointError(err)
		return
	}
	m.noteFrames(frames)
	if !m.opts.Checkpoints.AfterCommit(frames) {
		return
	}
	end := crashpoint.During("checkpoint-mid")
	err := m.db.QueryRow(`PRAGMA wal_checkpoint(PASSIVE)`).Scan(&busy, &frames, &done)
	end()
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

// checkpointer runs the background connection's PASSIVE checkpoints.
func (m *Member) checkpointer() {
	defer m.bgDone.Done()
	every := m.opts.Checkpoints.Background()
	if every <= 0 {
		return
	}
	t := time.NewTicker(every)
	defer t.Stop()
	for {
		select {
		case <-m.bgStop:
			return
		case <-t.C:
		}
		var busy, frames, done int64
		end := crashpoint.During("checkpoint-mid")
		err := m.bg.QueryRow(`PRAGMA wal_checkpoint(PASSIVE)`).Scan(&busy, &frames, &done)
		end()
		if err != nil {
			checkpointError(err)
			continue
		}
		m.ckptBg.Add(1)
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
