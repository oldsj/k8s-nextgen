package controllers

import (
	"context"
	"sync"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/decider"
	"github.com/oldsj/k8s-nextgen/internal/ident"
)

// Workers is each controller's worker count: the fair queue's MaxWaiting, so a controller
// rarely draws Q0101, and waits RetryAfter when it does.
const Workers = 4

// queue is a work queue of object identities, deduplicated: a key added while queued is
// queued once, and one added while a worker holds it runs again after. A key that fails
// is retried with backoff, 100 ms doubling to 10 s.
type queue struct {
	mu      sync.Mutex
	cond    *sync.Cond
	order   []ident.ID
	queued  map[ident.ID]bool
	running map[ident.ID]bool
	dirty   map[ident.ID]bool
	backoff map[ident.ID]time.Duration
	closed  bool
}

func newQueue() *queue {
	q := &queue{queued: map[ident.ID]bool{}, running: map[ident.ID]bool{}, dirty: map[ident.ID]bool{}, backoff: map[ident.ID]time.Duration{}}
	q.cond = sync.NewCond(&q.mu)
	return q
}

func (q *queue) Add(id ident.ID) {
	q.mu.Lock()
	defer q.mu.Unlock()
	switch {
	case q.running[id]:
		q.dirty[id] = true
	case !q.queued[id]:
		q.queued[id] = true
		q.order = append(q.order, id)
		q.cond.Signal()
	}
}

func (q *queue) AddAfter(id ident.ID, d time.Duration) {
	time.AfterFunc(d, func() { q.Add(id) })
}

func (q *queue) get() (ident.ID, bool) {
	q.mu.Lock()
	defer q.mu.Unlock()
	for len(q.order) == 0 && !q.closed {
		q.cond.Wait()
	}
	if q.closed {
		return ident.ID{}, false
	}
	id := q.order[0]
	q.order = q.order[1:]
	delete(q.queued, id)
	q.running[id] = true
	return id, true
}

// done releases a key. err != nil schedules a retry with backoff.
func (q *queue) done(id ident.ID, err error) {
	q.mu.Lock()
	delete(q.running, id)
	again := q.dirty[id]
	delete(q.dirty, id)
	var wait time.Duration
	if err != nil {
		wait = q.backoff[id]
		if wait == 0 {
			wait = decider.BackoffBase
		}
		q.backoff[id] = min(2*wait, decider.BackoffCap)
	} else {
		delete(q.backoff, id)
	}
	q.mu.Unlock()
	switch {
	case err != nil:
		q.AddAfter(id, wait)
	case again:
		q.Add(id)
	}
}

func (q *queue) close() {
	q.mu.Lock()
	q.closed = true
	q.cond.Broadcast()
	q.mu.Unlock()
}

// run starts the workers. Each calls f for one key at a time.
func (q *queue) run(ctx context.Context, f func(context.Context, ident.ID) error) {
	go func() {
		<-ctx.Done()
		q.close()
	}()
	for range Workers {
		go func() {
			for {
				id, ok := q.get()
				if !ok {
					return
				}
				q.done(id, f(ctx, id))
			}
		}()
	}
}
