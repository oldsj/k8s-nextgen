package controllers

// This file is not part of the first build. twin/run.sh lays it into the first build's
// controllers package with `go test -overlay`, so the real budgetEnd and decideAt run on the
// trace of TestBudgetUneven, and writes one line per step for the Rust port to match.

import (
	"fmt"
	"os"
	"testing"
	"time"
)

func TestRustCoreTwin(t *testing.T) {
	out := os.Getenv("TWIN_OUT")
	if out == "" {
		t.Skip("TWIN_OUT not set")
	}
	f, err := os.Create(out)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	const b, refill = 5, 100 * time.Millisecond
	var times []time.Duration
	now, seed := time.Duration(0), uint32(7)
	for range 5000 {
		seed = seed*1664525 + 1013904223
		now += time.Duration(seed>>20%180) * time.Millisecond
		until, held := decideAt(times, b, refill, now)
		fmt.Fprintf(f, "%d %d %v\n", now.Milliseconds(), until.Milliseconds(), held)
		if held && seed>>8%3 == 0 {
			now = until
			held = false
		}
		if !held {
			times = append(times, now)
		}
	}
	fmt.Fprintf(f, "decisions %d\n", len(times))
}
