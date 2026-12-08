// Package fairq is the fair write queue, which is also what makes admission
// one at a time. Only one turn is out at a time.
//
// The queue is a ring of tenants that have turns waiting, and inside each
// tenant a ring of actors. When a turn ends, the next tenant in the ring
// gives one turn, from its next actor. A tenant that becomes active joins
// the ring right after the tenant in service, and an actor joins its
// tenant's ring right after the actor in service. An actor may have at most
// MaxWaiting turns waiting; one more is refused at once with *OverShare.
//
// The bound: a request from a tenant or actor with nothing waiting waits for
// at most the turn in service, then runs its own, however many writes a
// runaway has sent.
package fairq

import (
	"context"
	"fmt"
	"slices"
	"sync"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/ident"
)

// Key names whose turn it is: a tenant, and an actor inside it.
type Key struct {
	Tenant ident.ID
	Actor  string
}

// Options are the queue's settings. Zero values take the defaults.
type Options struct {
	MaxWaiting int // turns waiting per actor; 4
}

// OverShare is the refusal of a turn when its actor already has MaxWaiting
// turns waiting. The caller formats it as Q0101 with the tenant's path.
type OverShare struct {
	Key        Key
	Waiting    int
	RetryAfter time.Duration // the waiting turns times the recent mean turn
}

func (e *OverShare) Error() string {
	return fmt.Sprintf("actor %s in tenant %s has %d writes waiting, its share; retry after %d ms",
		e.Key.Actor, e.Key.Tenant, e.Waiting, e.RetryAfter.Milliseconds())
}

// recentTurns is how many turn times Stats summarizes.
const recentTurns = 1000

// defaultTurn is the mean turn assumed before any turn has ended.
const defaultTurn = 10 * time.Millisecond

// Queue is the fair write queue.
type Queue struct {
	maxWaiting int

	mu      sync.Mutex
	busy    bool // a turn is out
	ring    []*tenantQ
	cur     int // the ring position of the tenant last served; -1 before the first
	tenants map[ident.ID]*tenantQ

	served, refused int64
	recent          []time.Duration // a ring of the last recentTurns turn times
	recentNext      int
}

type tenantQ struct {
	id     ident.ID
	actors []*actorQ
	cur    int
	byName map[string]*actorQ
}

type actorQ struct {
	name    string
	waiters []*waiter
}

type waiter struct {
	ready   chan struct{}
	granted bool
	turn    *Turn
}

// Turn is one turn out of the queue. End passes it on.
type Turn struct {
	q     *Queue
	start time.Time
	once  sync.Once
}

// New returns an empty queue.
func New(o Options) *Queue {
	if o.MaxWaiting <= 0 {
		o.MaxWaiting = 4
	}
	return &Queue{maxWaiting: o.MaxWaiting, cur: -1, tenants: map[ident.ID]*tenantQ{}}
}

// Wait returns when it is k's turn. It returns *OverShare at once if k
// already has MaxWaiting turns waiting, and ctx.Err() if ctx ends while it
// waits: the request leaves the queue and must not be proposed.
func (q *Queue) Wait(ctx context.Context, k Key) (*Turn, error) {
	q.mu.Lock()
	if !q.busy && len(q.ring) == 0 {
		q.busy = true
		q.served++
		q.mu.Unlock()
		return &Turn{q: q, start: time.Now()}, nil
	}
	t := q.tenants[k.Tenant]
	var a *actorQ
	if t != nil {
		a = t.byName[k.Actor]
	}
	if a != nil && len(a.waiters) >= q.maxWaiting {
		q.refused++
		e := &OverShare{Key: k, Waiting: len(a.waiters), RetryAfter: time.Duration(len(a.waiters)) * q.meanLocked()}
		q.mu.Unlock()
		return nil, e
	}
	if t == nil {
		t = &tenantQ{id: k.Tenant, cur: -1, byName: map[string]*actorQ{}}
		q.tenants[k.Tenant] = t
		q.ring = slices.Insert(q.ring, q.cur+1, t) // right after the tenant in service
	}
	if a == nil {
		a = &actorQ{name: k.Actor}
		t.byName[k.Actor] = a
		t.actors = slices.Insert(t.actors, t.cur+1, a) // right after the actor in service
	}
	w := &waiter{ready: make(chan struct{})}
	a.waiters = append(a.waiters, w)
	q.dispatchLocked()
	q.mu.Unlock()

	select {
	case <-w.ready:
		return w.turn, nil
	case <-ctx.Done():
	}
	q.mu.Lock()
	if w.granted {
		// The turn came as the caller left: pass it on unused.
		q.mu.Unlock()
		w.turn.End()
		return nil, ctx.Err()
	}
	q.removeLocked(t, a, w)
	q.mu.Unlock()
	return nil, ctx.Err()
}

// End ends the turn and gives the next one. It may be called more than once.
func (t *Turn) End() {
	t.once.Do(func() {
		q := t.q
		q.mu.Lock()
		q.noteLocked(time.Since(t.start))
		q.busy = false
		q.dispatchLocked()
		q.mu.Unlock()
	})
}

// dispatchLocked gives the next turn if none is out.
func (q *Queue) dispatchLocked() {
	if q.busy || len(q.ring) == 0 {
		return
	}
	q.cur = (q.cur + 1) % len(q.ring)
	t := q.ring[q.cur]
	t.cur = (t.cur + 1) % len(t.actors)
	a := t.actors[t.cur]
	w := a.waiters[0]
	q.removeLocked(t, a, w)
	q.busy = true
	q.served++
	w.granted = true
	w.turn = &Turn{q: q, start: time.Now()}
	close(w.ready)
}

// removeLocked takes w out of its actor, and the actor or tenant out of its
// ring once it has nothing waiting. A ring's position of the one in service
// moves back with a removal at or before it, so a newcomer still joins
// where that one was.
func (q *Queue) removeLocked(t *tenantQ, a *actorQ, w *waiter) {
	if i := slices.Index(a.waiters, w); i >= 0 {
		a.waiters = slices.Delete(a.waiters, i, i+1)
	}
	if len(a.waiters) > 0 {
		return
	}
	if i := slices.Index(t.actors, a); i >= 0 {
		t.actors = slices.Delete(t.actors, i, i+1)
		if i <= t.cur {
			t.cur--
		}
	}
	delete(t.byName, a.name)
	if len(t.actors) > 0 {
		return
	}
	if i := slices.Index(q.ring, t); i >= 0 {
		q.ring = slices.Delete(q.ring, i, i+1)
		if i <= q.cur {
			q.cur--
		}
	}
	delete(q.tenants, t.id)
}

func (q *Queue) noteLocked(d time.Duration) {
	if len(q.recent) < recentTurns {
		q.recent = append(q.recent, d)
		return
	}
	q.recent[q.recentNext] = d
	q.recentNext = (q.recentNext + 1) % recentTurns
}

func (q *Queue) meanLocked() time.Duration {
	if len(q.recent) == 0 {
		return defaultTurn
	}
	var sum time.Duration
	for _, d := range q.recent {
		sum += d
	}
	return sum / time.Duration(len(q.recent))
}

// Stats is the queue's state for display.
type Stats struct {
	Waiting   map[ident.ID]int // turns waiting per tenant
	Served    int64            // turns given
	OverShare int64            // turns refused over their actor's share
	// Over the last 1,000 turns that ended.
	RecentTurns                      int
	RecentMean, RecentP50, RecentMax time.Duration
}

// Stats returns the queue's figures.
func (q *Queue) Stats() Stats {
	q.mu.Lock()
	defer q.mu.Unlock()
	s := Stats{Waiting: map[ident.ID]int{}, Served: q.served, OverShare: q.refused, RecentTurns: len(q.recent)}
	for id, t := range q.tenants {
		for _, a := range t.actors {
			s.Waiting[id] += len(a.waiters)
		}
	}
	if len(q.recent) > 0 {
		s.RecentMean = q.meanLocked()
		sorted := slices.Clone(q.recent)
		slices.Sort(sorted)
		s.RecentP50 = sorted[len(sorted)/2]
		s.RecentMax = sorted[len(sorted)-1]
	}
	return s
}
