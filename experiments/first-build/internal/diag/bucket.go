package diag

import (
	"sync"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/ident"
)

// Buckets are the damping buckets, one per workload (plans/stage2.md, "Decided: the damping
// bound"): Size transitions, refilled by one every Refill. Every diagnosis decision for a
// workload draws on its one bucket: opening and ending each spend one, a replacement two. An
// end and a replacement each need two in the bucket, so the opening that may follow an end
// always has one: a failure where none was open always shows at once. A replacement or an end
// that finds the bucket short waits, and the stored diagnosis goes stale until it refills.
//
// They live in memory. After a restart each is rebuilt from the workload's diagnosis
// transitions in the last Size × Refill, so a restart does not refill it. A new revision of the
// workload refills it.
type Buckets struct {
	Size   int
	Refill time.Duration

	mu sync.Mutex
	m  map[ident.ID]*bucket
	// gone is the writes of the buckets forgotten, and one for each forget (Writes).
	gone uint64
}

type bucket struct {
	tokens float64
	at     time.Time
	rev    string
	damped *Damped
	// writes counts the calls that may have changed the bucket: a load, a refill, a spend, an
	// end or a replacement held back or released. It is kept with the bucket, so a write
	// through anything that shares it counts too.
	writes uint64
}

// Damped is an end or a replacement waiting for the bucket.
type Damped struct {
	ReadySince time.Time // an end: when the controller first saw the instance ready while it waited
	EndsAt     time.Time // when the bucket holds two again
	Code       string    // a replacement: the code that would replace the stored one
	Line       string    // a replacement: that code's first line, from the live facts
}

// Transition is one past diagnosis transition, for rebuilding a bucket: its time and its cost
// (the rows its decision wrote).
type Transition struct {
	At   time.Time
	Cost int
}

func NewBuckets(size int, refill time.Duration) *Buckets {
	return &Buckets{Size: size, Refill: refill, m: map[ident.ID]*bucket{}}
}

// Known says whether the workload's bucket is loaded.
func (b *Buckets) Known(w ident.ID) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.m[w] != nil
}

// Load rebuilds a bucket from past transitions, oldest first, as if full Size × Refill ago.
func (b *Buckets) Load(w ident.ID, rev string, past []Transition, now time.Time) {
	bk := &bucket{tokens: float64(b.Size), at: now.Add(-time.Duration(b.Size) * b.Refill), rev: rev}
	for _, t := range past {
		if t.At.Before(bk.at) {
			continue
		}
		b.refill(bk, t.At)
		bk.tokens -= float64(t.Cost)
	}
	b.refill(bk, now)
	b.mu.Lock()
	if old := b.m[w]; old != nil {
		bk.writes = old.writes
	}
	bk.writes++
	b.m[w] = bk
	b.mu.Unlock()
}

func (b *Buckets) refill(bk *bucket, now time.Time) {
	if now.After(bk.at) {
		bk.tokens = min(float64(b.Size), bk.tokens+float64(now.Sub(bk.at))/float64(b.Refill))
		bk.at = now
	}
}

func (b *Buckets) get(w ident.ID, now time.Time) *bucket {
	bk := b.m[w]
	if bk == nil {
		bk = &bucket{tokens: float64(b.Size), at: now}
		b.m[w] = bk
	}
	b.refill(bk, now)
	bk.writes++
	return bk
}

// Revision refills the bucket when the workload's revision changed.
func (b *Buckets) Revision(w ident.ID, rev string, now time.Time) {
	b.mu.Lock()
	defer b.mu.Unlock()
	bk := b.get(w, now)
	if bk.rev != rev {
		if bk.rev != "" {
			bk.tokens = float64(b.Size)
		}
		bk.rev = rev
	}
}

// CanEnd says whether an end or a replacement may be written now, and if not how long until
// it may.
func (b *Buckets) CanEnd(w ident.ID, now time.Time) (bool, time.Duration) {
	b.mu.Lock()
	defer b.mu.Unlock()
	bk := b.get(w, now)
	if bk.tokens >= 2 {
		return true, 0
	}
	return false, time.Duration((2 - bk.tokens) * float64(b.Refill))
}

// Spend takes n transitions from the bucket. An opening is never refused; it follows an end,
// which needed two, so the level stays at zero or above.
func (b *Buckets) Spend(w ident.ID, n int, now time.Time) {
	b.mu.Lock()
	defer b.mu.Unlock()
	bk := b.get(w, now)
	bk.tokens -= float64(n)
	bk.damped = nil
}

// SetDamped records an end waiting for the bucket; nil clears it.
func (b *Buckets) SetDamped(w ident.ID, wait time.Duration, now time.Time) {
	b.mu.Lock()
	defer b.mu.Unlock()
	bk := b.get(w, now)
	if bk.damped == nil || bk.damped.Code != "" {
		bk.damped = &Damped{ReadySince: now}
	}
	bk.damped.EndsAt = now.Add(wait)
}

// SetDampedReplace records a replacement waiting for the bucket: the code and line it would
// write.
func (b *Buckets) SetDampedReplace(w ident.ID, code, line string, wait time.Duration, now time.Time) {
	b.mu.Lock()
	defer b.mu.Unlock()
	bk := b.get(w, now)
	bk.damped = &Damped{Code: code, Line: line, EndsAt: now.Add(wait)}
}

func (b *Buckets) ClearDamped(w ident.ID) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if bk := b.m[w]; bk != nil {
		bk.damped = nil
		bk.writes++
	}
}

// Damping gives the waiting end, if any.
func (b *Buckets) Damping(w ident.ID) *Damped {
	b.mu.Lock()
	defer b.mu.Unlock()
	if bk := b.m[w]; bk != nil && bk.damped != nil {
		d := *bk.damped
		return &d
	}
	return nil
}

// Forget drops a retired workload's bucket.
func (b *Buckets) Forget(w ident.ID) {
	b.mu.Lock()
	if bk := b.m[w]; bk != nil {
		b.gone += bk.writes + 1
	}
	delete(b.m, w)
	b.mu.Unlock()
}

// Writes is how many calls may have changed these buckets since they were made, for status:
// a dry evaluation writes a copy (Clone), so asking explain or a what-if leaves it as it was.
func (b *Buckets) Writes() uint64 {
	b.mu.Lock()
	defer b.mu.Unlock()
	n := b.gone
	for _, bk := range b.m {
		n += bk.writes
	}
	return n
}

// Level gives the level of w's bucket at now, and whether the bucket is loaded. It changes
// nothing.
func (b *Buckets) Level(w ident.ID, now time.Time) (float64, bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	bk := b.m[w]
	if bk == nil {
		return 0, false
	}
	t := bk.tokens
	if now.After(bk.at) {
		t = min(float64(b.Size), t+float64(now.Sub(bk.at))/float64(b.Refill))
	}
	return t, true
}

// Clone gives a copy that holds only w's bucket, if it is loaded. A controller evaluated for
// explain, and not applied, reads and writes the copy, so the workload's own bucket is
// untouched.
func (b *Buckets) Clone(w ident.ID) *Buckets {
	c := NewBuckets(b.Size, b.Refill)
	b.mu.Lock()
	defer b.mu.Unlock()
	if bk := b.m[w]; bk != nil {
		cp := *bk
		if bk.damped != nil {
			d := *bk.damped
			cp.damped = &d
		}
		c.m[w] = &cp
	}
	return c
}
