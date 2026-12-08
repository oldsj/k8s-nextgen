package member

import (
	"context"

	"go.etcd.io/raft/v3/raftpb"
)

// subscribeBuffer is how far a subscriber may fall behind before its
// channel is closed.
const subscribeBuffer = 1024

type subscriber struct {
	ch   chan Entry
	from uint64
}

// Subscribe sends every applied entry from index from on, in order and
// with no gap: first those already applied, read back from the log, then
// each batch as it commits. The channel is closed when ctx ends, when the
// member closes, or when the subscriber falls 1,024 entries behind.
func (m *Member) Subscribe(ctx context.Context, from uint64) (<-chan Entry, error) {
	from = max(from, 1)
	if first, _ := m.log.Storage().FirstIndex(); from < first {
		return nil, ErrCompacted
	}
	ch := make(chan Entry, subscribeBuffer)
	go func() {
		next := from
		for {
			applied := m.applied.Load()
			if next <= applied {
				if !m.replay(ctx, ch, next, applied) {
					close(ch)
					return
				}
				next = applied + 1
				continue
			}
			// The apply loop publishes under m.mu, so no batch falls
			// between the last replayed index and the first live one.
			m.mu.Lock()
			if m.closed {
				m.mu.Unlock()
				close(ch)
				return
			}
			if m.applied.Load() == applied {
				s := &subscriber{ch: ch, from: next}
				m.subs = append(m.subs, s)
				m.mu.Unlock()
				<-ctx.Done()
				m.unsubscribe(s)
				return
			}
			m.mu.Unlock()
		}
	}()
	return ch, nil
}

// replay sends the applied entries lo..hi from the log.
func (m *Member) replay(ctx context.Context, ch chan Entry, lo, hi uint64) bool {
	failed, err := m.failedBetween(lo, hi)
	if err != nil {
		return false
	}
	for lo <= hi {
		ents, err := m.log.Storage().Entries(lo, hi+1, 8<<20)
		if err != nil { // raft.ErrCompacted: the log moved past us
			return false
		}
		for _, e := range ents {
			select {
			case ch <- toEntry(e, failed[e.GetIndex()]):
			case <-ctx.Done():
				return false
			}
		}
		lo = ents[len(ents)-1].GetIndex() + 1
	}
	return true
}

func (m *Member) failedBetween(lo, hi uint64) (map[uint64]string, error) {
	rows, err := m.bg.Query(`SELECT idx, reason FROM store_failed_entries WHERE idx BETWEEN ? AND ?`, lo, hi)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	failed := map[uint64]string{}
	for rows.Next() {
		var idx uint64
		var reason string
		if err := rows.Scan(&idx, &reason); err != nil {
			return nil, err
		}
		failed[idx] = reason
	}
	return failed, rows.Err()
}

func toEntry(e *raftpb.Entry, failed string) Entry {
	d := e.GetData()
	switch {
	case isConfChange(e) || len(d) == 0:
		return Entry{Index: e.GetIndex(), Internal: true}
	case len(d) < envelopeSize:
		return Entry{Index: e.GetIndex(), Failed: failed}
	}
	return Entry{Index: e.GetIndex(), Payload: d[envelopeSize:], Failed: failed}
}

// publish records a committed batch's last index and sends its entries to
// live subscribers. A subscriber whose buffer is full is dropped.
func (m *Member) publish(applied uint64, ents []Entry) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.applied.Store(applied)
	keep := m.subs[:0]
	for _, s := range m.subs {
		ok := true
		for _, e := range ents {
			if e.Index < s.from {
				continue
			}
			select {
			case s.ch <- e:
			default:
				ok = false
			}
			if !ok {
				break
			}
		}
		if ok {
			keep = append(keep, s)
		} else {
			close(s.ch)
		}
	}
	clear(m.subs[len(keep):])
	m.subs = keep
}

func (m *Member) unsubscribe(s *subscriber) {
	m.mu.Lock()
	defer m.mu.Unlock()
	for i, x := range m.subs {
		if x == s {
			m.subs = append(m.subs[:i], m.subs[i+1:]...)
			close(s.ch)
			return
		}
	}
}
