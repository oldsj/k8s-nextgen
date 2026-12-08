// Package decider sends one controller decision until admission answers it.
//
// The rules (plans/stage2.md, "Admitted like changesets"):
//   - Q0101 (the controller has its share of turns waiting): nothing was proposed. Wait the
//     RetryAfter it names, then send the same decision with the same request ID. Never drop it.
//   - An error that leaves the entry's fate unknown, such as the commit deadline: send the same
//     decision with the same request ID after a backoff (100 ms doubling to 10 s). If it
//     committed, admission replays its result.
//   - A rejection (D0101 stale and the rest): return it. The controller reads again and decides
//     again, with a new request ID, from its work queue's backoff.
//
// A controller that stays refused with Q0101 keeps waiting and resending, one decision per
// worker, and its other work waits in its queue; it never spins faster than RetryAfter.
package decider

import (
	"context"
	"errors"
	"sync/atomic"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/fairq"
)

const (
	BackoffBase = 100 * time.Millisecond
	BackoffCap  = 10 * time.Second
)

// Counters since the process started, for status: Q0101 refusals met, resends after an
// unknown result, and the longest a decision waited from its first send to its answer.
var (
	Refusals    atomic.Int64
	Unknown     atomic.Int64
	LongestWait atomic.Int64 // nanoseconds
)

func noteWait(d time.Duration) {
	for {
		cur := LongestWait.Load()
		if int64(d) <= cur || LongestWait.CompareAndSwap(cur, int64(d)) {
			return
		}
	}
}

// Do sends d until admission commits, replays or rejects it, or ctx ends.
func Do(ctx context.Context, a *admission.Admitter, p authz.Principal, d admission.Decision) (admission.Result, error) {
	backoff := BackoffBase
	start := time.Now()
	for {
		res, err := a.Decide(ctx, p, d)
		if err == nil {
			noteWait(time.Since(start))
			return res, nil
		}
		var rej *admission.Rejected
		if errors.As(err, &rej) || ctx.Err() != nil {
			noteWait(time.Since(start))
			return res, err
		}
		wait := backoff
		var over *fairq.OverShare
		if errors.As(err, &over) {
			Refusals.Add(1)
			wait = max(over.RetryAfter, 10*time.Millisecond)
		} else {
			Unknown.Add(1)
			backoff = min(2*backoff, BackoffCap)
		}
		select {
		case <-ctx.Done():
			return res, err
		case <-time.After(wait):
		}
	}
}
