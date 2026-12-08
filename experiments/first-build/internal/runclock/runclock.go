// Package runclock is the running clock: time that passes only while this
// process runs. A SIGSTOP, a suspended VM or a starved process stops it, so
// the control plane's own absence never counts against the nodes
// (plans/stage2.md, "The long-pause rule").
//
// A goroutine reads the monotonic clock every tick (100 ms). If a reading
// comes more than the threshold (1 s) after the one before, everything
// beyond one tick counts as paused. Now folds in any gap first, so a reading
// taken right after a pause never counts the pause, even before the ticker
// runs. A pause shorter than the threshold is not detected and counts as
// running time. A pause is counted as at most its real length, short by
// up to one tick, so running time runs ahead of the time the process really
// ran by at most a tick per pause. A wait on this clock is never shorter
// than the same wait in real time.
//
// It imports nothing of this module.
package runclock

import (
	"sync"
	"time"
)

// Running is time since the clock started, less the time paused.
type Running time.Duration

// Seconds is r in seconds.
func (r Running) Seconds() float64 { return time.Duration(r).Seconds() }

// Pause is one detected pause.
type Pause struct {
	Start  time.Time     // wall time, about when it began
	Length time.Duration // as counted: the gap less one tick
	Gap    time.Duration // between the readings either side; the stop lasted at most this
}

// keptPauses is how many pauses Pauses returns, the newest last.
const keptPauses = 64

// Clock is a running clock.
type Clock struct {
	tick, threshold time.Duration

	mu         sync.Mutex
	start      time.Time // with its monotonic reading
	last       time.Time // the last observation
	paused     time.Duration
	resumeRun  Running
	resumeWall time.Time
	pauses     []Pause
	count      int

	stop     chan struct{}
	stopOnce sync.Once
}

// Start starts a clock with a 100 ms tick and a 1 s threshold. The start
// counts as a resume.
func Start() *Clock { return StartWith(100*time.Millisecond, time.Second) }

// StartWith starts a clock with the given tick and threshold.
func StartWith(tick, threshold time.Duration) *Clock {
	now := time.Now()
	c := &Clock{
		tick: tick, threshold: threshold,
		start: now, last: now, resumeWall: now,
		stop: make(chan struct{}),
	}
	go c.run()
	return c
}

func (c *Clock) run() {
	t := time.NewTicker(c.tick)
	defer t.Stop()
	for {
		select {
		case <-c.stop:
			return
		case <-t.C:
			c.mu.Lock()
			c.observeLocked(time.Now())
			c.mu.Unlock()
		}
	}
}

// Stop ends the clock's goroutine. Now still works, folding in gaps itself.
func (c *Clock) Stop() { c.stopOnce.Do(func() { close(c.stop) }) }

// observeLocked folds in the gap since the last observation.
func (c *Clock) observeLocked(now time.Time) {
	gap := now.Sub(c.last) // monotonic
	c.last = now
	if gap <= c.threshold {
		return
	}
	p := gap - c.tick
	c.paused += p
	c.count++
	c.pauses = append(c.pauses, Pause{Start: now.Add(-p).Round(0), Length: p, Gap: gap})
	if len(c.pauses) > keptPauses {
		c.pauses = c.pauses[len(c.pauses)-keptPauses:]
	}
	c.resumeRun = Running(now.Sub(c.start) - c.paused)
	c.resumeWall = now.Round(0)
}

// Now returns the running time.
func (c *Clock) Now() Running {
	c.mu.Lock()
	defer c.mu.Unlock()
	now := time.Now()
	c.observeLocked(now)
	return Running(now.Sub(c.start) - c.paused)
}

// LastResume returns the running and wall time of the last resume, or of
// the start.
func (c *Clock) LastResume() (Running, time.Time) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.observeLocked(time.Now())
	return c.resumeRun, c.resumeWall
}

// Pauses returns the last 64 pauses, oldest first.
func (c *Clock) Pauses() []Pause {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.observeLocked(time.Now())
	return append([]Pause(nil), c.pauses...)
}

// Paused returns how many pauses there have been since the start, and their
// total length.
func (c *Clock) Paused() (count int, total time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.observeLocked(time.Now())
	return c.count, c.paused
}

// Lag is how far running time is behind monotonic time since the start:
// the total paused. The server shows it as running_lag_ms.
func (c *Clock) Lag() time.Duration {
	_, total := c.Paused()
	return total
}
