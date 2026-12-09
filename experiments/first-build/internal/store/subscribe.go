package store

import (
	"context"
	"errors"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store/member"
)

// Subscribe streams the rows of every applied entry after from, in log order, as changes that
// match f. A controller reads at index X, then subscribes from X. Failed entries write nothing
// and send nothing. The channel closes when ctx ends, when the store closes, or when the
// subscriber falls 1,024 entries behind.
func (s *store) Subscribe(ctx context.Context, from rev.Index, f Filter) (<-chan Change, error) {
	ch, err := s.m.Subscribe(ctx, from.I+1)
	if errors.Is(err, member.ErrCompacted) {
		return nil, ErrCompacted
	}
	if err != nil {
		return nil, err
	}
	out := make(chan Change, 256)
	go func() {
		defer close(out)
		for me := range ch {
			if me.Internal || me.Failed != "" || len(me.Payload) == 0 {
				continue
			}
			e, err := entry.Decode(me.Payload)
			if err != nil {
				return
			}
			for _, kr := range e.KindRevs {
				s.mu.Lock()
				s.krs[kr.ID] = kr
				s.mu.Unlock()
			}
			cs := e.Changeset
			for _, r := range e.Rows {
				if (!f.Tenant.IsZero() && r.Tenant != f.Tenant) || (!f.Kind.IsZero() && !s.isKind(ctx, r.KindRev, f.Kind)) {
					continue
				}
				o := Object{ID: r.ID, Tenant: r.Tenant, KindRev: r.KindRev, Name: r.Name, Rev: r.Rev,
					Index: rev.Index{Gen: e.Gen, I: me.Index}, Writer: r.Writer, Fields: r.Set}
				if kr, err := s.cachedKindRev(ctx, r.KindRev); err == nil {
					o.Kind = kr.Kind
				}
				switch {
				case cs != nil:
					o.Changeset = cs.ID
				case e.Decision != nil:
					o.Changeset = e.Decision.ID
				}
				switch r.Op {
				case entry.Retire:
					o.State = Retiring
				case entry.Tombstone:
					o.State = Retired
				case entry.Move:
					// A migration's rewrite: every field, in the new revision; the object's
					// state is the one it had (plans/stage3.md, slice 3).
					if r.Retiring {
						o.State = Retiring
					}
				}
				select {
				case out <- Change{Index: o.Index, Op: r.Op, Object: o}:
				case <-ctx.Done():
					return
				}
			}
		}
	}()
	return out, nil
}

func (s *store) cachedKindRev(ctx context.Context, id [16]byte) (kinds.KindRev, error) {
	s.mu.Lock()
	kr, ok := s.krs[id]
	s.mu.Unlock()
	if ok {
		return kr, nil
	}
	// One of the server's readers, under the read rules (readers.go, readcheck.go).
	r, done, err := s.readTx(ctx, DefaultBudget.Time, s.server)
	if err != nil {
		return kinds.KindRev{}, err
	}
	defer done()
	return s.kindRev(r, id)
}

func (s *store) isKind(ctx context.Context, krID, kind [16]byte) bool {
	kr, err := s.cachedKindRev(ctx, krID)
	return err == nil && kr.Kind == kind
}
