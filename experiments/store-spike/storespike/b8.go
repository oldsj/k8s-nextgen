package main

import (
	"encoding/json"
	"sync"
	"sync/atomic"
	"time"
)

// ---- B8: leader kill (the kill itself is done from outside, by scripts/b8.sh) ----

type pendingEntry struct {
	b    []byte
	sent atomic.Int64 // unix ns of last send
}

func (m *Member) runB8(g *gen) {
	m.pending = &sync.Map{}
	var issued, retries atomic.Int64
	mk := func(seq, t0 int64, ph string) *Entry {
		e := g.decision(seq, t0, ph)
		issued.Add(1)
		return e
	}
	// retry loop: re-propose (same request ID, same bytes) anything not applied here within 2 s
	stop := make(chan struct{})
	go func() {
		tk := time.NewTicker(500 * time.Millisecond)
		defer tk.Stop()
		for {
			select {
			case <-stop:
				return
			case <-tk.C:
			}
			now := time.Now().UnixNano()
			m.pending.Range(func(k, v any) bool {
				pe := v.(*pendingEntry)
				if now-pe.sent.Load() > int64(2*time.Second) {
					pe.sent.Store(now)
					retries.Add(1)
					if err := m.n.Propose(contextBG, pe.b); err != nil {
						m.propErr.Add(1)
					}
				}
				return true
			})
		}
	}()
	// stall detector: longest interval with no applied index progress on this member
	var maxStall time.Duration
	var stallAt float64
	go func() {
		last, lastT := m.applied.Load(), time.Now()
		for {
			select {
			case <-stop:
				return
			default:
			}
			time.Sleep(5 * time.Millisecond)
			if a := m.applied.Load(); a != last {
				if d := time.Since(lastT); d > maxStall {
					maxStall, stallAt = d, lastT.Sub(m.start).Seconds()
				}
				last, lastT = a, time.Now()
			}
		}
	}()
	m.phase.Store("b8")
	m.openLoopTracked(m.o.Rate, m.o.Dur, "b8", mk)
	// drain: wait for every issued request to be applied here, up to 30 s
	t := time.Now()
	for time.Since(t) < 30*time.Second {
		n := 0
		m.pending.Range(func(_, _ any) bool { n++; return true })
		if n == 0 {
			break
		}
		time.Sleep(200 * time.Millisecond)
	}
	close(stop)
	lost := 0
	m.pending.Range(func(_, _ any) bool { lost++; return true })
	m.mu.Lock()
	p := m.ph("b8")
	uniq, dups := p.Applied, p.Dup
	m.mu.Unlock()
	m.setExtra("b8", map[string]any{"issued": issued.Load(), "applied_unique": uniq, "dup_suppressed": dups, "unapplied_after_30s": lost,
		"retries": retries.Load(), "max_apply_stall_ms": float64(maxStall.Microseconds()) / 1000, "stall_started_s": stallAt,
		"drain_ms": float64(time.Since(t).Microseconds()) / 1000})
}

// openLoopTracked is openLoop that records every proposal in m.pending for retry.
func (m *Member) openLoopTracked(rate float64, dur time.Duration, ph string, mk func(seq, t0 int64, ph string) *Entry) {
	m.openLoop(rate, dur, func() string { return ph }, func(seq, t0 int64, ph string) *Entry {
		e := mk(seq, t0, ph)
		b, _ := json.Marshal(e)
		pe := &pendingEntry{b: b}
		pe.sent.Store(time.Now().UnixNano())
		m.pending.Store(e.ReqID, pe)
		return e
	})
}
