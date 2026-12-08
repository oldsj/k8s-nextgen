package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"os"
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/fairq"
	"github.com/oldsj/k8s-nextgen/internal/ident"
)

// debugFairq simulates the fair queue with an admitter whose every turn
// takes --turn, a runaway actor with --writers concurrent writers, and a
// newcomer that applies one changeset at a time after --runaway-for. It runs
// four cases: (a) the newcomer in another tenant, (b) the newcomer as another
// actor in the runaway's tenant, and (c) and (d) the same against a runaway of
// only 2 writers in a closed loop. Each of those waits half a turn after its
// reply, as a client's round trip, so its next write arrives during the other
// writer's turn: the runaway never has a turn waiting when its own ends. It needs no store and no disk.
func debugFairq(args []string) int {
	fs := flag.NewFlagSet("debug fairq", flag.ContinueOnError)
	writers := fs.Int("writers", 32, "the runaway's concurrent writers")
	turn := fs.Duration("turn", 5*time.Millisecond, "how long the simulated admitter holds each turn")
	warm := fs.Duration("runaway-for", time.Second, "how long the runaway runs before the newcomer's first request")
	samples := fs.Int("samples", 20, "the newcomer's requests, one at a time, 50 ms apart")
	tree := fs.Bool("tree", false, "run the tree cases instead: the queue turn by turn, each request checked against the bound")
	if err := fs.Parse(args); err != nil {
		return exitError
	}
	if *tree {
		if !debugFairqTree() {
			fmt.Println("\nFAIL: a request waited longer than the bound")
			return exitError
		}
		fmt.Println("\nok: every request within 1 + (k+1) x the product of (1 + s_i) over its path")
		return exitOK
	}
	fmt.Printf("fair queue simulation: a %v admitter, %d runaway writers as actor loop, MaxWaiting 4\n", *turn, *writers)
	ok := true
	for _, c := range []struct {
		name, newcomerTenant string
		writers              int
	}{
		{"(a) newcomer owner in tenant root/demo", "root/demo", *writers},
		{"(b) newcomer owner in the runaway's tenant root/loop", "root/loop", *writers},
		{"(c) a closed-loop runaway of 2 writers; newcomer owner in tenant root/demo", "root/demo", 2},
		{"(d) a closed-loop runaway of 2 writers; newcomer owner in root/loop", "root/loop", 2},
	} {
		fmt.Printf("\n%s\n", c.name)
		if !simulateFairq(c.newcomerTenant, c.writers, *turn, *warm, *samples, c.writers > 4, c.writers <= 4) {
			ok = false
		}
	}
	if !ok {
		fmt.Println("\nFAIL: a newcomer waited longer than two turns, or 2 s, or nothing was refused")
		return exitError
	}
	fmt.Println("\nok: each newcomer's request took at most two turns; the 32-writer runaway was refused over its share")
	return exitOK
}

// simulateFairq runs one case. A runaway of 4 writers or fewer cannot be over its share, so
// refusals are required only when wantRefusals.
// With roundTrip, each runaway writer waits half a turn after each reply.
func simulateFairq(newcomerTenant string, writers int, turn, warm time.Duration, samples int, wantRefusals, roundTrip bool) bool {
	q := fairq.New(fairq.Options{})
	paths := map[ident.ID]string{}
	loopT := ident.New()
	paths[loopT] = "root/loop"
	demoT := loopT
	if newcomerTenant != "root/loop" {
		demoT = ident.New()
		paths[demoT] = newcomerTenant
	}

	ctx, stop := context.WithCancel(context.Background())
	var wg sync.WaitGroup
	var runawayTurns, refusals atomic.Int64
	var firstRefusal atomic.Pointer[string]
	for range writers {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for ctx.Err() == nil {
				t, err := q.Wait(ctx, fairq.Key{Tenant: loopT, Actor: "loop"})
				var over *fairq.OverShare
				switch {
				case errors.As(err, &over):
					refusals.Add(1)
					msg := fmt.Sprintf("error[Q0101] actor %s in tenant %s has %d writes waiting, its share; retry after %d ms",
						over.Key.Actor, paths[over.Key.Tenant], over.Waiting, over.RetryAfter.Milliseconds())
					firstRefusal.CompareAndSwap(nil, &msg)
					time.Sleep(over.RetryAfter)
				case err != nil:
					return
				default:
					time.Sleep(turn)
					t.End()
					runawayTurns.Add(1)
					if roundTrip {
						time.Sleep(turn / 2)
					}
				}
			}
		}()
	}

	time.Sleep(warm)
	var waits, totals []time.Duration
	for range samples {
		t0 := time.Now()
		wctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		t, err := q.Wait(wctx, fairq.Key{Tenant: demoT, Actor: "owner"})
		cancel()
		if err != nil {
			fmt.Fprintf(os.Stderr, "newcomer: %v\n", err)
			stop()
			wg.Wait()
			return false
		}
		waits = append(waits, time.Since(t0))
		time.Sleep(turn)
		t.End()
		totals = append(totals, time.Since(t0))
		time.Sleep(50 * time.Millisecond)
	}
	before := runawayTurns.Load()
	time.Sleep(100 * time.Millisecond)
	stillGoing := runawayTurns.Load() > before
	stop()
	wg.Wait()

	s := q.Stats()
	slices.Sort(waits)
	slices.Sort(totals)
	maxWait, maxTotal := waits[len(waits)-1], totals[len(totals)-1]
	bound := 2*s.RecentMax + time.Millisecond
	ms := func(d time.Duration) string { return fmt.Sprintf("%.1f ms", float64(d.Microseconds())/1000) }
	fmt.Printf("  turns served %d (runaway %d); over-share refusals %d\n", s.Served, runawayTurns.Load(), refusals.Load())
	if p := firstRefusal.Load(); p != nil {
		fmt.Printf("  first refusal: %s\n", *p)
	}
	fmt.Printf("  turn times over the last %d: p50 %s, max %s\n", s.RecentTurns, ms(s.RecentP50), ms(s.RecentMax))
	fmt.Printf("  newcomer, %d requests: wait for its turn p50 %s, max %s (%.2f longest turns); whole request p50 %s, max %s (%.2f longest turns)\n",
		len(totals), ms(waits[len(waits)/2]), ms(maxWait), float64(maxWait)/float64(s.RecentMax),
		ms(totals[len(totals)/2]), ms(maxTotal), float64(maxTotal)/float64(s.RecentMax))
	fmt.Printf("  bound: 2 x the longest turn + 1 ms = %s; first-in, first-out estimate: %d x p50 = %s\n",
		ms(bound), writers, ms(time.Duration(writers)*s.RecentP50))
	fmt.Printf("  the runaway kept committing after the newcomer: %v\n", stillGoing)
	return maxTotal <= bound && (refusals.Load() > 0 || !wantRefusals) && stillGoing
}
