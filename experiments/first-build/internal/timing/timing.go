// Package timing holds every duration of stage 2, real and scaled, in one
// struct (plans/stage2.md, "Timing, real and in the script"). Scaling keeps
// every ratio between them, except the running clock's tick and pause
// threshold, which are never scaled.
package timing

import "time"

// Settings are the durations in force.
type Settings struct {
	Ping          time.Duration // keepalive
	Silence       time.Duration // the agent reconnects after this long without a frame (3 keepalives)
	Fresh         time.Duration // a report judges current state only while its echoed tick is this young
	Expiry        time.Duration // a session expires this long after it was last heard
	ReconnectBase time.Duration // the agent's reconnect backoff: base, doubling, full jitter
	ReconnectCap  time.Duration

	Settle           time.Duration // ready this long, in one fresh report, converges an outcome
	ProgressDeadline time.Duration // an outcome not converged by then fails (assumed choice 8)
	BackoffBase      time.Duration // restart backoff: base, doubling
	BackoffCap       time.Duration
	ResetAfter       time.Duration // ready this long resets the failures in a row

	Refill     time.Duration // the damping bucket gains one transition this often
	FlipWindow time.Duration // the view counts readiness changes over this window
	Bucket     int           // the damping bucket's size
	ChildOOM   time.Duration // R0108 ends after this long with no new child killed for memory

	MinUp           time.Duration // the agent's readiness needs the process up this long
	FakePull        time.Duration // the fake node's image pull
	FakeExitOnStart time.Duration // the fake node's exit before MinUp

	PauseTick      time.Duration // the running clock's tick; never scaled
	PauseThreshold time.Duration // a later reading counts as a pause; never scaled

	// Scale is what Scaled divided the durations by: 0 or 1 for the real values. A duration
	// that a stored declaration states, such as a controller's decision budget's refill, is
	// divided by it where it is used. It is not one of Fields.
	Scale int
}

// Real gives the real values.
func Real() Settings {
	return Settings{
		Ping: 5 * time.Second, Silence: 15 * time.Second, Fresh: 15 * time.Second, Expiry: 30 * time.Second,
		ReconnectBase: 500 * time.Millisecond, ReconnectCap: 30 * time.Second,
		Settle: 10 * time.Second, ProgressDeadline: 10 * time.Minute,
		BackoffBase: 5 * time.Second, BackoffCap: 5 * time.Minute, ResetAfter: 10 * time.Minute,
		Refill: 100 * time.Second, FlipWindow: 10 * time.Minute, Bucket: 6, ChildOOM: 10 * time.Minute,
		MinUp: time.Second, FakePull: 300 * time.Millisecond, FakeExitOnStart: 800 * time.Millisecond,
		PauseTick: 100 * time.Millisecond, PauseThreshold: time.Second,
	}
}

// Scaled divides every duration by n, except the running clock's two. The
// server's --progress-deadline then overrides the scaled deadline. n below
// 2 returns s unchanged.
func (s Settings) Scaled(n int) Settings {
	if n < 2 {
		return s
	}
	d := func(v *time.Duration) { *v /= time.Duration(n) }
	for _, v := range []*time.Duration{
		&s.Ping, &s.Silence, &s.Fresh, &s.Expiry, &s.ReconnectBase, &s.ReconnectCap,
		&s.Settle, &s.ProgressDeadline, &s.BackoffBase, &s.BackoffCap, &s.ResetAfter,
		&s.Refill, &s.FlipWindow, &s.ChildOOM, &s.MinUp, &s.FakePull, &s.FakeExitOnStart,
	} {
		d(v)
	}
	s.Scale = max(s.Scale, 1) * n
	return s
}

// Grace is how long after a start or resume no session expires and no
// wall-time deadline passes: Expiry + ReconnectCap + Ping.
func (s Settings) Grace() time.Duration { return s.Expiry + s.ReconnectCap + s.Ping }

// Field is one setting for display.
type Field struct {
	Name  string // as status prints it, in milliseconds: "expiry_ms"
	Value int64
}

// Fields lists the settings in a fixed order, Grace included, for status.
func (s Settings) Fields() []Field {
	ms := func(d time.Duration) int64 { return d.Milliseconds() }
	return []Field{
		{"ping_ms", ms(s.Ping)}, {"silence_ms", ms(s.Silence)}, {"fresh_ms", ms(s.Fresh)},
		{"expiry_ms", ms(s.Expiry)}, {"reconnect_base_ms", ms(s.ReconnectBase)}, {"reconnect_cap_ms", ms(s.ReconnectCap)},
		{"grace_ms", ms(s.Grace())}, {"settle_ms", ms(s.Settle)}, {"progress_deadline_ms", ms(s.ProgressDeadline)},
		{"backoff_base_ms", ms(s.BackoffBase)}, {"backoff_cap_ms", ms(s.BackoffCap)}, {"reset_after_ms", ms(s.ResetAfter)},
		{"refill_ms", ms(s.Refill)}, {"flip_window_ms", ms(s.FlipWindow)}, {"bucket", int64(s.Bucket)}, {"child_oom_ms", ms(s.ChildOOM)},
		{"min_up_ms", ms(s.MinUp)}, {"fake_pull_ms", ms(s.FakePull)}, {"fake_exit_on_start_ms", ms(s.FakeExitOnStart)},
		{"pause_tick_ms", ms(s.PauseTick)}, {"pause_threshold_ms", ms(s.PauseThreshold)},
	}
}
