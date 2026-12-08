package main

import (
	"math"
	"sync"
)

// Hist is a log-bucket histogram of microseconds, buckets 2% wide.
type Hist struct {
	b   [1400]uint32
	n   uint64
	max float64
}

var lnStep = math.Log(1.02)

func (h *Hist) Add(us float64) {
	if us < 1 {
		us = 1
	}
	i := int(math.Log(us) / lnStep)
	if i >= len(h.b) {
		i = len(h.b) - 1
	}
	h.b[i]++
	h.n++
	if us > h.max {
		h.max = us
	}
}

func (h *Hist) Merge(o *Hist) {
	for i, v := range o.b {
		h.b[i] += v
	}
	h.n += o.n
	if o.max > h.max {
		h.max = o.max
	}
}

// Q returns quantile q in milliseconds (bucket upper edge).
func (h *Hist) Q(q float64) float64 {
	if h.n == 0 {
		return 0
	}
	target := uint64(math.Ceil(q * float64(h.n)))
	var c uint64
	for i, v := range h.b {
		c += uint64(v)
		if c >= target {
			v := math.Exp(float64(i+1)*lnStep) / 1000
			if v > h.max/1000 {
				v = h.max / 1000
			}
			return v
		}
	}
	return h.max / 1000
}

func (h *Hist) MaxMs() float64 { return h.max / 1000 }

type LockedHist struct {
	mu sync.Mutex
	h  *Hist
}

func NewLockedHist() *LockedHist     { return &LockedHist{h: &Hist{}} }
func (l *LockedHist) Add(us float64) { l.mu.Lock(); l.h.Add(us); l.mu.Unlock() }
func (l *LockedHist) Swap() *Hist {
	l.mu.Lock()
	h := l.h
	l.h = &Hist{}
	l.mu.Unlock()
	return h
}
