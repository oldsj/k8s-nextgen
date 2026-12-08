// Package admission plans, approves and applies changesets, one turn at a time. Slice 3 builds
// only Run, which writes the seed.
package admission

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/fairq"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

type Options struct {
	SchemaBudget int          // 10,000
	MaxChanges   int          // 1,000
	Budget       store.Budget // store.DefaultBudget
	// Deadline bounds one proposal's wait for its apply. Past it the entry's fate is unknown,
	// and admission stops the process. 30 s.
	Deadline time.Duration
}

type Admitter struct {
	s store.Store
	q *fairq.Queue // slice 6 wires it in; slice 4 uses a mutex
	o Options
}

func New(s store.Store, q *fairq.Queue, o Options) *Admitter {
	if o.SchemaBudget == 0 {
		o.SchemaBudget = 10_000
	}
	if o.MaxChanges == 0 {
		o.MaxChanges = 1_000
	}
	if o.Budget == (store.Budget{}) {
		o.Budget = store.DefaultBudget
	}
	if o.Deadline == 0 {
		o.Deadline = 30 * time.Second
	}
	return &Admitter{s: s, q: q, o: o}
}

// Seeded says what Run found: the bootstrap's log index, and whether Run wrote it.
type Seeded struct {
	Index   rev.Index
	Written bool
}

// Run waits until the member has applied every entry in its log, then writes the seed if the
// store has none. A crash after the bootstrap entry is saved therefore never yields a second
// bootstrap: the restart applies the saved one before Run looks. Nothing is admitted before Run
// returns.
func (a *Admitter) Run(ctx context.Context) (Seeded, error) {
	for deadline := time.Now().Add(a.o.Deadline); ; {
		st := a.s.Status()
		if st.Applied.I >= st.Last {
			break
		}
		if time.Now().After(deadline) {
			return Seeded{}, fmt.Errorf("admission: the member applied %d of %d entries within %v", st.Applied.I, st.Last, a.o.Deadline)
		}
		select {
		case <-ctx.Done():
			return Seeded{}, ctx.Err()
		case <-time.After(10 * time.Millisecond):
		}
	}
	if st := a.s.Status(); st.Generation != 0 {
		return Seeded{Index: rev.Index{Gen: st.Generation, I: st.BootstrapIndex}}, nil
	}
	e := entry.FromSeed(kinds.Seed(rev.First))
	cctx, cancel := context.WithTimeout(ctx, a.o.Deadline)
	defer cancel()
	c, err := a.s.Commit(cctx, e)
	if err != nil {
		return Seeded{}, fmt.Errorf("admission: the seed's fate is unknown: %w", err)
	}
	if c.Failed != "" {
		return Seeded{}, errors.New("admission: the seed failed to apply: " + c.Failed)
	}
	return Seeded{Index: c.Index, Written: true}, nil
}

// CrashPoints are the crash points this package declares (slice 6 adds admit-propose).
var CrashPoints = []string{}
