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
// A suspend can stop the monotonic clock too (Go's time package: the monotonic clock may stop
// while the computer sleeps), so each reading also compares the wall clock's movement, read
// without its monotonic part, with the monotonic clock's. When the wall clock moved ahead by
// more than the threshold, the difference is a pause too, with cause "wall". A forward step of
// the wall clock looks the same, and costs one grace period. A backward step is ignored.
//
// The cluster's running time continues across restarts: SetBase sets it, once the last log
// entry's running time is known, and Cluster reads it.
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
	Length time.Duration // as counted: the gap less one tick, or the wall clock's lead
	Gap    time.Duration // between the readings either side, by the monotonic clock
	Cause  string        // "monotonic": a gap between readings; "wall": the wall clock moved ahead
}

// Causes of a pause.
const (
	CauseMonotonic = "monotonic"
	CauseWall      = "wall"
)

// At places a running time on a time line, for code that computes with time.Time. The
// result is not a wall time: compare it only with other values from At.
func At(r Running) time.Time { return time.Unix(0, 0).UTC().Add(time.Duration(r)) }

// keptPauses is how many pauses Pauses returns, the newest last.
const keptPauses = 64

// Clock is a running clock.
type Clock struct {
	tick, threshold time.Duration

	mu         sync.Mutex
	start      time.Time // with its monotonic reading
	last       time.Time // the last observation
	lastWall   time.Time // the last observation's wall reading, without its monotonic part
	base       Running   // the cluster's running time less this clock's, once SetBase runs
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
		start: now, last: now, lastWall: now.Round(0), resumeWall: now,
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
	wall := now.Round(0)
	lead := wall.Sub(c.lastWall) - gap // how far the wall clock moved ahead of the monotonic clock
	c.last, c.lastWall = now, wall
	var mono, p time.Duration
	cause := CauseMonotonic
	if gap > c.threshold {
		mono = gap - c.tick
	}
	p = mono
	if lead > c.threshold {
		// The monotonic clock did not count this time, so running time already leaves it
		// out; it is a pause for its resume, and for the record.
		p += lead
		cause = CauseWall
	}
	if p <= 0 {
		return
	}
	c.paused += mono
	c.count++
	c.pauses = append(c.pauses, Pause{Start: wall.Add(-p), Length: p, Gap: gap, Cause: cause})
	if len(c.pauses) > keptPauses {
		c.pauses = c.pauses[len(c.pauses)-keptPauses:]
	}
	c.resumeRun = c.runningLocked(now)
	c.resumeWall = wall
}

// runningLocked is this clock's running time at now.
func (c *Clock) runningLocked(now time.Time) Running {
	return Running(now.Sub(c.start) - c.paused)
}

// SetBase makes the cluster's running time last from now on: the last log entry's running
// time at a start. It only moves the cluster's running time forward.
func (c *Clock) SetBase(last Running) {
	c.mu.Lock()
	defer c.mu.Unlock()
	now := time.Now()
	c.observeLocked(now)
	if b := last - c.runningLocked(now); b > c.base {
		c.base = b
	}
}

// Cluster is the cluster's running time: the base SetBase gave, plus this clock's running time.
func (c *Clock) Cluster() Running {
	c.mu.Lock()
	defer c.mu.Unlock()
	now := time.Now()
	c.observeLocked(now)
	return c.base + c.runningLocked(now)
}

// LastResumeCluster is the last resume, or the start, in the cluster's running time.
func (c *Clock) LastResumeCluster() Running {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.observeLocked(time.Now())
	return c.base + c.resumeRun
}

// Now returns the running time.
func (c *Clock) Now() Running {
	c.mu.Lock()
	defer c.mu.Unlock()
	now := time.Now()
	c.observeLocked(now)
	return c.runningLocked(now)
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

// Paused returns how many pauses there have been since the start, and the time they took
// from the monotonic clock. A wall pause takes none: the monotonic clock did not count it.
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
