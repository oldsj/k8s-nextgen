// Package fairq is the fair write queue, which is also what makes admission
// one at a time. Only one turn is out at a time.
//
// When a turn ends, the next goes to the tenant with turns waiting that was
// served least recently, and inside it to the actor with turns waiting that
// was served least recently. One never served counts as served longest ago;
// ties go by arrival. Each actor's own turns are first in, first out. The
// queue remembers when each tenant and actor was last served after it has
// nothing waiting, so leaving and rejoining gains nothing. An actor may have
// at most MaxWaiting turns waiting; one more is refused at once with
// *OverShare.
//
// The bound, in turns, counting the turn in service and the request's own.
// Say n tenants have turns waiting, and the request's tenant has m actors
// waiting, its own included.
//   - A tenant is served after at most one turn of each other waiting tenant
//     served less recently than it: within 1 + (n-1) + 1 turns. A tenant with
//     nothing waiting that writes (a newcomer, or a closed-loop writer between
//     writes) comes back with the time it was last served, so a runaway that
//     was just served goes behind everyone else.
//   - An actor is served after at most one turn of each other actor of its
//     tenant served less recently than it, and each of those tenant turns
//     waits for the other tenants: within 1 + (n-1) + (m-1)*n + 1 turns.
//   - A newcomer (never served, or not for 65,536 turns) is served less
//     recently than anyone served, so it waits only behind earlier newcomers.
//     A newcomer tenant alone goes next: 2 turns. A newcomer actor in an active
//     tenant goes at its tenant's next turn: within 1 + (n-1) + 1 turns.
//
// The bound counts turns, not time: a large changeset is one long turn.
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

// forget is how many turns a tenant or actor with nothing waiting is
// remembered. One forgotten counts as never served: it gains a turn ahead of
// others only by having written nothing for this many turns.
const forget = 1 << 16

// Queue is the fair write queue.
type Queue struct {
	maxWaiting int

	mu      sync.Mutex
	busy    bool // a turn is out
	seq     int64
	tenants map[ident.ID]*tenantQ // every tenant remembered, waiting or not
	waiting int                   // turns waiting, in all

	served, refused int64
	recent          []time.Duration // a ring of the last recentTurns turn times
	recentNext      int
}

type tenantQ struct {
	id      ident.ID
	last    int64 // the turn it was last served at; 0 never
	arrived int64 // when it last went from nothing waiting to waiting
	waiting int
	actors  map[string]*actorQ
}

type actorQ struct {
	name    string
	last    int64
	arrived int64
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
	return &Queue{maxWaiting: o.MaxWaiting, tenants: map[ident.ID]*tenantQ{}}
}

// Wait returns when it is k's turn. It returns *OverShare at once if k
// already has MaxWaiting turns waiting, and ctx.Err() if ctx ends while it
// waits: the request leaves the queue and must not be proposed.
func (q *Queue) Wait(ctx context.Context, k Key) (*Turn, error) {
	q.mu.Lock()
	t := q.tenants[k.Tenant]
	if t == nil {
		t = &tenantQ{id: k.Tenant, actors: map[string]*actorQ{}}
		q.tenants[k.Tenant] = t
	}
	a := t.actors[k.Actor]
	if a == nil {
		a = &actorQ{name: k.Actor}
		t.actors[k.Actor] = a
	}
	if !q.busy && q.waiting == 0 {
		q.grantLocked(t, a)
		q.mu.Unlock()
		return &Turn{q: q, start: time.Now()}, nil
	}
	if len(a.waiters) >= q.maxWaiting {
		q.refused++
		e := &OverShare{Key: k, Waiting: len(a.waiters), RetryAfter: time.Duration(len(a.waiters)) * q.meanLocked()}
		q.mu.Unlock()
		return nil, e
	}
	q.seq++
	if t.waiting == 0 {
		t.arrived = q.seq
	}
	if len(a.waiters) == 0 {
		a.arrived = q.seq
	}
	w := &waiter{ready: make(chan struct{})}
	a.waiters = append(a.waiters, w)
	t.waiting++
	q.waiting++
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
	for i, x := range a.waiters {
		if x == w {
			a.waiters = append(a.waiters[:i], a.waiters[i+1:]...)
			t.waiting--
			q.waiting--
			break
		}
	}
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

// before reports whether (last, arrived) a is served ahead of b.
func before(alast, aarr, blast, barr int64) bool {
	if alast != blast {
		return alast < blast
	}
	return aarr < barr
}

// grantLocked marks t and a served now, and the queue busy.
func (q *Queue) grantLocked(t *tenantQ, a *actorQ) {
	q.seq++
	t.last, a.last = q.seq, q.seq
	q.busy = true
	q.served++
	if q.served%4096 == 0 {
		q.forgetLocked()
	}
}

// dispatchLocked gives the next turn if none is out.
func (q *Queue) dispatchLocked() {
	if q.busy || q.waiting == 0 {
		return
	}
	var t *tenantQ
	for _, x := range q.tenants {
		if x.waiting > 0 && (t == nil || before(x.last, x.arrived, t.last, t.arrived)) {
			t = x
		}
	}
	var a *actorQ
	for _, x := range t.actors {
		if len(x.waiters) > 0 && (a == nil || before(x.last, x.arrived, a.last, a.arrived)) {
			a = x
		}
	}
	w := a.waiters[0]
	a.waiters = a.waiters[1:]
	t.waiting--
	q.waiting--
	q.grantLocked(t, a)
	w.granted = true
	w.turn = &Turn{q: q, start: time.Now()}
	close(w.ready)
}

// forgetLocked drops tenants and actors with nothing waiting that were last
// served more than forget turns ago.
func (q *Queue) forgetLocked() {
	old := q.seq - forget
	for id, t := range q.tenants {
		for name, a := range t.actors {
			if len(a.waiters) == 0 && a.last < old {
				delete(t.actors, name)
			}
		}
		if t.waiting == 0 && t.last < old && len(t.actors) == 0 {
			delete(q.tenants, id)
		}
	}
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
		if t.waiting > 0 {
			s.Waiting[id] = t.waiting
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
