package gateway

// The bounds on code exchanges (plans/c4-sign-in.md, "Build log: fixes from the second
// independent check"). A callback with a state the gateway issued and any code at all makes
// the gateway call the provider's token endpoint. States are free to anyone, so without a
// bound a flood of junk codes becomes a flood of calls to the provider. Two token buckets
// stand before every call: one per source, one for all sources.
//
// A bucket that is empty costs the caller nothing but the wait: the state is not used up and
// the code is not sent, so reloading the same address a moment later works.

import (
	"net/netip"
	"sync"
	"time"
)

const (
	// One source: 30 exchanges at once, then one a second. A source is an IPv4 address or an
	// IPv6 /64. A household behind one address signs in a few times a day.
	srcBurst  = 30
	srcPerSec = 1.0
	// All sources: 60 at once, then 20 a second: at most 12,060 in the 10 minutes a state
	// lives, well under usedMax, so the list of used states cannot be filled.
	allBurst  = 60
	allPerSec = 20.0
	// srcMax bounds the table of sources. Past it, sources not yet in the table share one
	// bucket, so the table never grows and a new source is never let past the bounds.
	srcMax = 8192
)

type bucket struct {
	tokens float64
	last   time.Time
}

// fill brings a bucket up to now.
func (b *bucket) fill(now time.Time, burst, perSec float64) {
	if b.last.IsZero() {
		b.tokens, b.last = burst, now
		return
	}
	if d := now.Sub(b.last).Seconds(); d > 0 {
		b.tokens = min(burst, b.tokens+d*perSec)
		b.last = now
	}
}

type tokenLimit struct {
	mu   sync.Mutex
	all  bucket
	over bucket // shared by sources that do not fit the table
	by   map[netip.Prefix]*bucket
}

// source is the key a request is counted under: the peer's IPv4 address, or its IPv6 /64.
func source(remoteAddr string) netip.Prefix {
	ap, err := netip.ParseAddrPort(remoteAddr)
	if err != nil {
		return netip.Prefix{} // every unparsed peer shares one key
	}
	a := ap.Addr().Unmap().WithZone("")
	bits := 32
	if a.Is6() {
		bits = 64
	}
	p, _ := a.Prefix(bits)
	return p
}

// back returns what take took, for an exchange that was let through and then not made.
func (l *tokenLimit) back(src netip.Prefix) {
	l.mu.Lock()
	defer l.mu.Unlock()
	b := l.by[src]
	if b == nil {
		b = &l.over
	}
	b.tokens = min(srcBurst, b.tokens+1)
	l.all.tokens = min(allBurst, l.all.tokens+1)
}

// take lets one exchange through, or says which bound refused it: "source" or "all".
func (l *tokenLimit) take(src netip.Prefix, now time.Time) string {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.by == nil {
		l.by = map[netip.Prefix]*bucket{}
	}
	b := l.by[src]
	if b == nil {
		if len(l.by) >= srcMax {
			// Forget the sources whose buckets are full again: they are as good as new.
			for k, v := range l.by {
				if now.Sub(v.last).Seconds()*srcPerSec >= srcBurst {
					delete(l.by, k)
				}
			}
		}
		if len(l.by) >= srcMax {
			b = &l.over
		} else {
			b = &bucket{}
			l.by[src] = b
		}
	}
	b.fill(now, srcBurst, srcPerSec)
	if b.tokens < 1 {
		return "source"
	}
	l.all.fill(now, allBurst, allPerSec)
	if l.all.tokens < 1 {
		return "all"
	}
	b.tokens--
	l.all.tokens--
	return ""
}
