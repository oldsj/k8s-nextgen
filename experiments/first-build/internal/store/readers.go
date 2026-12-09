package store

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"
	"sync"
	"time"
)

// The reader connections. One pool of eight, split by two counters: four for the server's
// own work (start-up, the controllers, the sessions, the secrets service, admission for a
// controller) and four for the API (its own reads, and every read made under a request's
// context, ForAPIRequest). A burst of API reads cannot take the connections the controllers need,
// and the reverse. A read first takes a place on its counter; the member's pool has one
// connection for every place, so the read then opens without waiting.
//
// Waiting for a place fails after ReadWait with ErrReadersBusy, naming the counter. A wait
// therefore never runs to a read's budget (60 s for the server's walks): a held read that
// would have stalled every reader fails in 1.5 s instead. The read's time budget starts once
// its place is held.
//
// Cost: eight SQLite connections, each parsing the schema once, a cost that grows with the
// number of kinds. A busy server returns errors after 1.5 s instead of waiting.
const (
	DefaultServerReaders = 4
	DefaultAPIReaders    = 4
)

// ReadWait is how long a read waits for a place on its counter.
const ReadWait = 1500 * time.Millisecond

// ErrReadersBusy matches the error of a read that waited ReadWait for a place.
var ErrReadersBusy = errors.New("store: readers busy")

// busyErr reads "store: all 4 API readers are in use (waited 1.5 s)" and is ErrReadersBusy.
type busyErr string

func (e busyErr) Error() string        { return string(e) }
func (e busyErr) Is(target error) bool { return target == ErrReadersBusy }

// readers is one counter over the shared pool.
type readers struct {
	name  string // "server" or "API", for the error
	slots chan struct{}
	mu    sync.Mutex
	sites map[*heldRead]string // where each place was taken, for the error
}

func newReaders(name string, n int) *readers {
	return &readers{name: name, slots: make(chan struct{}, n), sites: map[*heldRead]string{}}
}

// take waits up to ReadWait for a place for the read h records, and returns the call that
// gives it back, once. The error names the places the readers were taken at.
func (p *readers) take(ctx context.Context, h *heldRead) (func(), error) {
	select {
	case p.slots <- struct{}{}:
	default:
		t := time.NewTimer(ReadWait)
		defer t.Stop()
		select {
		case p.slots <- struct{}{}:
		case <-t.C:
			return nil, busyErr(fmt.Sprintf("store: all %d %s readers are in use (waited %.1f s), held from %s",
				cap(p.slots), p.name, ReadWait.Seconds(), p.holders()))
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	p.mu.Lock()
	p.sites[h] = h.site
	p.mu.Unlock()
	var once sync.Once
	return func() {
		once.Do(func() {
			p.mu.Lock()
			delete(p.sites, h)
			p.mu.Unlock()
			<-p.slots
		})
	}, nil
}

// holders lists the places the readers are held from: "controllers/x.go:12, api/server.go:202".
func (p *readers) holders() string {
	p.mu.Lock()
	defer p.mu.Unlock()
	s := make([]string, 0, len(p.sites))
	for _, site := range p.sites {
		s = append(s, site)
	}
	slices.Sort(s)
	return strings.Join(s, ", ")
}

// handle is a Store whose reads draw on one counter. Open returns the server's; ForAPI gives
// the API's over the same store.
type handle struct {
	*store
	r *readers
}

// ForAPI returns a handle on the same store whose reads draw on the API's readers. The API
// server is given this one; everything else keeps the handle Open returned.
func ForAPI(s Store) Store {
	if h, ok := s.(*handle); ok {
		return &handle{store: h.store, r: h.store.api}
	}
	return s
}

// apiKey marks a context as an API request's (ForAPIRequest).
type apiKey struct{}

// ForAPIRequest marks ctx as an API request's. Every read made under it draws on the API's
// readers, whichever handle makes it: admission holds the server's handle, but its reads for
// a person's apply are the API's, and must not wait behind the server's own walks over every
// tenant.
func ForAPIRequest(ctx context.Context) context.Context {
	return context.WithValue(ctx, apiKey{}, true)
}

func (h *handle) Read(ctx context.Context, b Budget) (View, error) {
	p := h.r
	if ctx.Value(apiKey{}) != nil {
		p = h.store.api
	}
	return h.store.read(ctx, b, p)
}
func (h *handle) Status() Status { return h.store.status(h.r) }
