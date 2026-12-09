package main

import (
	"flag"
	"fmt"
	"os"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/runclock"
	"github.com/oldsj/k8s-nextgen/internal/timing"
)

// debugClock runs the running clock for --for of monotonic time, printing
// running time each second and each pause as it is detected. Stop it with
// kill -STOP and continue it with kill -CONT to see a pause (cause monotonic), or sleep the
// machine (cause wall, when the monotonic clock stopped during the sleep).
func debugClock(args []string) int {
	fs := flag.NewFlagSet("debug clock", flag.ContinueOnError)
	dur := fs.Duration("for", 10*time.Second, "how long to run, in monotonic time")
	if err := fs.Parse(args); err != nil {
		return exitError
	}
	t := timing.Real()
	c := runclock.StartWith(t.PauseTick, t.PauseThreshold)
	defer c.Stop()
	start := time.Now()
	fmt.Printf("running clock: pid %d, tick %v, pause threshold %v, for %v\n", os.Getpid(), t.PauseTick, t.PauseThreshold, *dur)
	s := func(d time.Duration) string { return fmt.Sprintf("%.1f s", d.Seconds()) }
	seen := 0
	nextPrint := time.Second
	for {
		time.Sleep(50 * time.Millisecond)
		run := c.Now()
		mono := time.Since(start)
		ps := c.Pauses()
		count, _ := c.Paused()
		for i := len(ps) - (count - seen); i < len(ps); i++ {
			if i < 0 {
				continue
			}
			p := ps[i]
			if p.Cause == runclock.CauseWall {
				fmt.Printf("pause %s, cause wall (the wall clock moved %s ahead of the monotonic clock, which moved %s; resumed %s)\n",
					s(p.Length), s(p.Length), s(p.Gap), p.Start.Add(p.Length).Format("15:04:05.000"))
				continue
			}
			fmt.Printf("pause %s, cause monotonic (counted %s, the gap less one tick; resumed %s)\n", s(p.Gap), s(p.Length), p.Start.Add(p.Length).Format("15:04:05.000"))
		}
		seen = count
		if mono >= nextPrint {
			fmt.Printf("monotonic %s, running %s\n", s(mono), s(time.Duration(run)))
			for nextPrint <= mono {
				nextPrint += time.Second
			}
		}
		if mono >= *dur {
			count, total := c.Paused()
			rr, rw := c.LastResume()
			fmt.Printf("end: monotonic %s, running %s, paused %s in %d pauses; last resume at running %s (%s)\n",
				s(mono), s(time.Duration(run)), s(total), count, s(time.Duration(rr)), rw.Format("15:04:05.000"))
			return exitOK
		}
	}
}
