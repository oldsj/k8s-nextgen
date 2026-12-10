package controllers

import (
	"testing"
	"time"
)

// decideAt asks the budget's rule at now, as the runtime does with what the store holds: the
// newest decision's time and the bth newest's.
func decideAt(times []time.Duration, b int64, refill, now time.Duration) (until time.Duration, held bool) {
	if int64(len(times)) < b {
		return 0, false
	}
	return budgetEnd(b, refill, 2, times[len(times)-1], times[int64(len(times))-b], now)
}

// bound checks the statement the rule exists for, on every run of consecutive decisions: n
// decisions span at least (n - b) refills, so any T holds at most b + T/refill of them.
func bound(t *testing.T, times []time.Duration, b int64, refill time.Duration) {
	t.Helper()
	for i := range times {
		for j := i; j < len(times); j++ {
			if n := int64(j - i + 1); time.Duration(n-b)*refill > times[j]-times[i] {
				t.Fatalf("%d decisions in %s: more than %d + T/%s", n, times[j]-times[i], b, refill)
			}
		}
	}
}

// A controller that decides again as soon as it may: a burst of b, then one every refill.
func TestBudgetLoop(t *testing.T) {
	const b, refill = 20, 3 * time.Second
	var times []time.Duration
	now := time.Duration(0)
	for len(times) < 200 {
		if until, held := decideAt(times, b, refill, now); held {
			now = until // the due time: invoked again then
			continue
		}
		times = append(times, now)
		now += time.Millisecond
	}
	bound(t, times, b, refill)
	if times[b-1] != (b-1)*time.Millisecond {
		t.Fatalf("the burst of %d ended at %s", b, times[b-1])
	}
	for i := b; i < len(times); i++ {
		if d := times[i] - times[i-1]; d != refill {
			t.Fatalf("decision %d came %s after the one before, not one refill", i+1, d)
		}
	}
	// After b x refill with no decision the burst is there again.
	now = times[len(times)-1] + b*refill
	for range b {
		if _, held := decideAt(times, b, refill, now); held {
			t.Fatalf("held at %s, %d refills after the last decision, with %d made since", now, b, len(times)-200)
		}
		times = append(times, now)
	}
	if _, held := decideAt(times, b, refill, now); !held {
		t.Fatal("a second burst was not held at its end")
	}
	bound(t, times, b, refill)
}

// Decisions asked for at uneven moments, some waited for and some dropped when held: the
// bound holds for every window.
func TestBudgetUneven(t *testing.T) {
	const b, refill = 5, 100 * time.Millisecond
	var times []time.Duration
	now, seed := time.Duration(0), uint32(7)
	for range 5000 {
		seed = seed*1664525 + 1013904223
		now += time.Duration(seed>>20%180) * time.Millisecond
		until, held := decideAt(times, b, refill, now)
		if held && seed>>8%3 == 0 {
			now = until
			held = false
		}
		if !held {
			times = append(times, now)
		}
	}
	if len(times) < 1000 {
		t.Fatalf("only %d decisions were made", len(times))
	}
	bound(t, times, b, refill)
}
