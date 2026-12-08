// Package fairq is the fair write queue, which is also what makes admission
// one at a time. Only one turn is out at a time.
//
// Fairness follows the tenant tree. Each tenant is a node, its child tenants
// and its own actors are its children, and an actor holds that actor's turns
// first in, first out. When a turn ends, the next is chosen from the top:
// at each node, among the children with turns waiting, the one served least
// recently, then the same inside it, down to an actor. A subtree shares its
// parent's turn: a tenant with a thousand children gets, among its siblings,
// the same share as a tenant with none. One never served counts as served
// longest ago; ties go by arrival. A node with nothing waiting keeps the turn
// it was last served for at least 65,536 turns (Forget), so leaving and
// rejoining gains nothing. An actor may have at most MaxWaiting turns
// waiting; one more is refused at once with *OverShare.
//
// The bound, in turns, counting the turn in service and the request's own.
// Take a request whose actor has nothing else waiting, on the path
// x1 (a child of the top), x2, ..., xd (its actor). Let s_i be the siblings
// of x_i that have a turn waiting at some time during the wait and were
// served less recently than x_i. Each such sibling is chosen at most once
// before x_i, because once chosen it is served more recently than x_i. Every
// turn before the request's own goes to one of them at some level, so the
// request waits at most 1 + s_1 + s_2 + ... + s_d + 1 turns. A request
// behind k of its actor's own turns waits at most k + 1 times that.
//
// What this does and does not stop. A writer that spreads over many tenants
// or actors inside its own tenant still has one share at its own tenant's
// level, so it gains nothing against tenants outside it. A writer with N
// siblings of the victim's tenant (or of any of its ancestors) that write
// gets N turns to the victim's one each round; only whoever may create
// tenants at that level can add siblings there, and at the top that is
// whoever may create tenants directly under the root.
//
// The bound counts turns, not time: a large changeset is one long turn.
//
// A dispatch costs O(d log w): d levels, and a heap of the w waiting
// children at each.
package fairq

import (
	"container/heap"
	"context"
	"fmt"
	"slices"
	"sync"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/ident"
)

// Key names whose turn it is: a tenant, and an actor inside it. Wait puts
// the tenant directly under the queue's top, as a path of one tenant;
// WaitIn places it under its ancestors.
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

// Forget is how many turns a node with nothing waiting is remembered after
// it was last served, at least. The queue sweeps every sweepEvery turns, so
// a node is dropped between Forget and Forget + sweepEvery turns after. One
// forgotten counts as never served: it gains a turn ahead of others only by
// having written nothing for this many turns.
const Forget = 1 << 16

const sweepEvery = 1 << 12

// childKey names a child under its parent: a tenant by identity, or an actor
// by name.
type childKey struct {
	actor  bool
	tenant ident.ID
	name   string
}

// node is a tenant or an actor.
type node struct {
	parent  *node
	key     childKey
	last    int64 // the turn it was last served at; 0 never
	arrived int64 // when it last went from nothing waiting to waiting
	waiting int   // turns waiting in it and below
	hidx    int   // its index in its parent's heap; -1 when not waiting
	kids    map[childKey]*node
	ready   kidHeap   // the children with turns waiting
	waiters []*waiter // an actor's turns
}

// Queue is the fair write queue.
type Queue struct {
	maxWaiting int

	mu     sync.Mutex
	busy   bool  // a turn is out
	turns  int64 // turns given; a node's last is one of these
	arrive int64 // arrivals; a node's arrived is one of these
	top    *node

	refused    int64
	recent     []time.Duration // a ring of the last recentTurns turn times
	recentNext int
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
	return &Queue{maxWaiting: o.MaxWaiting, top: newNode(nil, childKey{})}
}

func newNode(parent *node, k childKey) *node {
	return &node{parent: parent, key: k, hidx: -1, kids: map[childKey]*node{}}
}

// actorLocked finds or makes the actor's node.
func (q *Queue) actorLocked(ancestors []ident.ID, k Key) *node {
	n := q.top
	for _, id := range append(slices.Clip(ancestors), k.Tenant) {
		ck := childKey{tenant: id}
		c := n.kids[ck]
		if c == nil {
			c = newNode(n, ck)
			n.kids[ck] = c
		}
		n = c
	}
	ck := childKey{actor: true, name: k.Actor}
	a := n.kids[ck]
	if a == nil {
		a = newNode(n, ck)
		n.kids[ck] = a
	}
	return a
}

// Wait returns when it is k's turn. It returns *OverShare at once if k
// already has MaxWaiting turns waiting, and ctx.Err() if ctx ends while it
// waits: the request leaves the queue and must not be proposed. The tenant
// sits directly under the queue's top; it is WaitIn with no ancestors.
func (q *Queue) Wait(ctx context.Context, k Key) (*Turn, error) {
	return q.WaitIn(ctx, nil, k)
}

// WaitIn is Wait with the tenant placed under its ancestors: their
// identities from the root down, the root included and k.Tenant left out.
// Callers must give one tenant the same ancestors every time, or it is two
// nodes.
func (q *Queue) WaitIn(ctx context.Context, ancestors []ident.ID, k Key) (*Turn, error) {
	q.mu.Lock()
	a := q.actorLocked(ancestors, k)
	if q.busy && len(a.waiters) >= q.maxWaiting {
		q.refused++
		e := &OverShare{Key: k, Waiting: len(a.waiters), RetryAfter: time.Duration(len(a.waiters)) * q.meanLocked()}
		q.mu.Unlock()
		return nil, e
	}
	w := &waiter{ready: make(chan struct{})}
	a.waiters = append(a.waiters, w)
	for n := a; n.parent != nil; n = n.parent {
		n.waiting++
		if n.waiting == 1 {
			q.arrive++
			n.arrived = q.arrive
			heap.Push(&n.parent.ready, n)
		}
	}
	q.top.waiting++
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
	if i := slices.Index(a.waiters, w); i >= 0 {
		a.waiters = slices.Delete(a.waiters, i, i+1)
		q.leaveLocked(a)
	}
	q.mu.Unlock()
	return nil, ctx.Err()
}

// leaveLocked takes one waiting turn off a and its ancestors, and takes each
// node left with nothing waiting out of its parent's heap.
func (q *Queue) leaveLocked(a *node) {
	for n := a; n.parent != nil; n = n.parent {
		n.waiting--
		if n.waiting == 0 {
			heap.Remove(&n.parent.ready, n.hidx)
		}
	}
	q.top.waiting--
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

// dispatchLocked gives the next turn if none is out: down from the top, at
// each node the waiting child served least recently.
func (q *Queue) dispatchLocked() {
	if q.busy || q.top.waiting == 0 {
		return
	}
	n := q.top
	for !n.key.actor {
		n = n.ready[0]
	}
	w := n.waiters[0]
	n.waiters = n.waiters[1:]
	q.turns++
	// Mark the path served now, bottom up, then fix each node's place in its
	// parent's heap.
	for x := n; x.parent != nil; x = x.parent {
		x.last = q.turns
		x.waiting--
		if x.waiting == 0 {
			heap.Remove(&x.parent.ready, x.hidx)
		} else {
			heap.Fix(&x.parent.ready, x.hidx)
		}
	}
	q.top.waiting--
	q.busy = true
	if q.turns%sweepEvery == 0 {
		q.forgetLocked(q.top, q.turns-Forget)
	}
	w.granted = true
	w.turn = &Turn{q: q, start: time.Now()}
	close(w.ready)
}

// forgetLocked drops the nodes below n with nothing waiting, nothing
// remembered below them, and last served before old. It visits every node,
// once per sweepEvery turns.
func (q *Queue) forgetLocked(n *node, old int64) {
	for k, c := range n.kids {
		q.forgetLocked(c, old)
		if c.waiting == 0 && len(c.kids) == 0 && c.last < old {
			delete(n.kids, k)
		}
	}
}

// kidHeap orders waiting children by (last served, arrived).
type kidHeap []*node

func (h kidHeap) Len() int { return len(h) }
func (h kidHeap) Less(i, j int) bool {
	if h[i].last != h[j].last {
		return h[i].last < h[j].last
	}
	return h[i].arrived < h[j].arrived
}
func (h kidHeap) Swap(i, j int) {
	h[i], h[j] = h[j], h[i]
	h[i].hidx, h[j].hidx = i, j
}
func (h *kidHeap) Push(x any) {
	n := x.(*node)
	n.hidx = len(*h)
	*h = append(*h, n)
}
func (h *kidHeap) Pop() any {
	old := *h
	n := old[len(old)-1]
	old[len(old)-1] = nil
	*h = old[:len(old)-1]
	n.hidx = -1
	return n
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
	Waiting   map[ident.ID]int // turns waiting per tenant, in its own actors
	Served    int64            // turns given
	OverShare int64            // turns refused over their actor's share
	// Over the last 1,000 turns that ended.
	RecentTurns                      int
	RecentMean, RecentP50, RecentMax time.Duration
}

// Stats returns the queue's figures. It visits only the nodes with turns
// waiting.
func (q *Queue) Stats() Stats {
	q.mu.Lock()
	defer q.mu.Unlock()
	s := Stats{Waiting: map[ident.ID]int{}, Served: q.turns, OverShare: q.refused, RecentTurns: len(q.recent)}
	var walk func(n *node)
	walk = func(n *node) {
		for _, c := range n.ready {
			if c.key.actor {
				s.Waiting[n.key.tenant] += len(c.waiters)
			} else {
				walk(c)
			}
		}
	}
	walk(q.top)
	if len(q.recent) > 0 {
		s.RecentMean = q.meanLocked()
		sorted := slices.Clone(q.recent)
		slices.Sort(sorted)
		s.RecentP50 = sorted[len(sorted)/2]
		s.RecentMax = sorted[len(sorted)-1]
	}
	return s
}
