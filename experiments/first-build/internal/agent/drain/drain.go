// Package drain is `nextgen agent drain` (plans/home-cluster.md, 2.1): a clean stop of every
// instance on the node, run by its own unit at machine shutdown, once the agent has stopped and
// before the volumes, LVM and the network go down. For each execution that has not ended, all
// at once, it sends the stop the control plane sends (TERM), waits up to that execution's stop
// grace, then kills it. It is the agent's own direct stop without the cleanup: the next boot
// clears what is left, as it does after any restart of the node. It refuses while a live agent
// holds the state directory's lock, and stops nothing then.
//
// It needs no Linux of its own: the sandbox is an interface, so its order (TERM, grace, KILL)
// is tested on any machine against a fake.
package drain

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sync"
	"syscall"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/agent/state"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

// Sandbox is what drain needs of runsc: sandbox.Runsc has both.
type Sandbox interface {
	Kill(id, sig string) error // TERM or KILL to the container's main process
	State(id string) string    // "running", "created", "stopped", or "" when runsc does not know it
}

// DefaultGrace is the agent's stop grace for an assignment that names none, and for a record
// with no assignment.
const DefaultGrace = 10 * time.Second

// Options are drain's inputs. The times are for tests; zero takes the default.
type Options struct {
	Dir       string // the agent's state directory
	Sandbox   Sandbox
	Out       io.Writer
	AfterKill time.Duration // how long to wait for the exit after KILL (default 3 s, as the agent's own direct stop)
	Poll      time.Duration // how often exit.json is read (default 50 ms)
	AskEvery  time.Duration // how often runsc is asked whether the container is gone (default 500 ms)
}

// Run drains the node. It returns 0 when every execution it found ended, 1 when it refused or
// one did not end even after KILL.
func Run(o Options) int {
	if o.AfterKill <= 0 {
		o.AfterKill = 3 * time.Second
	}
	if o.Poll <= 0 {
		o.Poll = 50 * time.Millisecond
	}
	if o.AskEvery <= 0 {
		o.AskEvery = 500 * time.Millisecond
	}
	say := func(format string, a ...any) { fmt.Fprintf(o.Out, "nextgen agent drain: "+format+"\n", a...) }
	if _, err := os.Stat(filepath.Join(o.Dir, "exec")); errors.Is(err, os.ErrNotExist) {
		say("no executions under %s: nothing to stop", o.Dir)
		return 0
	}
	// The agent's own lock, taken without waiting. A live agent holds it for its whole life, so
	// a drain beside it refuses before it reads a record; held here until the end, it also keeps
	// an agent started meanwhile from taking back an execution half stopped.
	lf, err := os.OpenFile(filepath.Join(o.Dir, "lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		say("%v", err)
		return 1
	}
	defer lf.Close()
	if err := syscall.Flock(int(lf.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		say("refusing: another process holds the lock of %s (%v): the live agent, or another drain; drain stops nothing while either runs. Stop the agent first: stopping it leaves every instance running. Run as nextgen-drain's stop, this refusal still leaves the unit stopped, so it does not drain at shutdown until it starts again: systemctl start nextgen-drain, or the agent's next start, which starts it", o.Dir, err)
		return 1
	}
	recs, err := (&state.Dir{Path: o.Dir}).Records()
	if err != nil {
		say("%v", err)
		return 1
	}
	var todo []*state.Record
	for _, r := range recs {
		if r.Phase != state.Started { // preparing: no container was started; ended: cleaned up
			continue
		}
		if e, _ := state.ReadExit(filepath.Join(o.Dir, "exec", r.ID)); e != nil {
			continue
		}
		todo = append(todo, r)
	}
	if len(todo) == 0 {
		say("no execution is running: nothing to stop")
		return 0
	}
	t0 := time.Now()
	var mu sync.Mutex
	var wg sync.WaitGroup
	stopped, killed, gone, left := 0, 0, 0, 0
	var longest time.Duration
	for _, r := range todo {
		wg.Add(1)
		go func(r *state.Record) {
			defer wg.Done()
			res, line := stop(o, r)
			mu.Lock()
			defer mu.Unlock()
			switch res {
			case resStopped:
				stopped++
			case resKilled:
				killed++
			case resGone:
				gone++
			default:
				left++
			}
			fmt.Fprintln(o.Out, line)
		}(r)
		if g := grace(r); g > longest {
			longest = g
		}
	}
	wg.Wait()
	say("%d stopped, %d killed after their grace, %d already gone, %d did not end, in %s (the longest grace was %s)",
		stopped, killed, gone, left, time.Since(t0).Round(time.Millisecond), longest)
	if left > 0 {
		return 1
	}
	return 0
}

type result int

const (
	resStopped result = iota // ended within its grace after TERM
	resKilled                // killed after its grace, and ended
	resGone                  // not running when drain began
	resLeft                  // did not end even after KILL
)

// stop is one execution: TERM, up to its grace, KILL, up to AfterKill.
func stop(o Options, r *state.Record) (result, string) {
	name := r.ID
	var a nodeproto.Assignment
	if len(r.Assignment) > 0 && json.Unmarshal(r.Assignment, &a) == nil && a.WorkloadName != "" {
		name = fmt.Sprintf("%s (workload %s)", r.ID, a.WorkloadName)
	}
	if st := o.Sandbox.State(r.ID); st == "" || st == "stopped" {
		return resGone, fmt.Sprintf("%s: not running (runsc: %s); nothing sent", name, orNone(st))
	}
	g := grace(r)
	t0 := time.Now()
	// An error is a container that has just ended, or a stop that waits out its grace, as the
	// agent's own stop does.
	o.Sandbox.Kill(r.ID, "TERM")
	if waitEnd(o, r, g) {
		return resStopped, fmt.Sprintf("%s: stopped in %s (its grace %s)", name, since(t0), g)
	}
	o.Sandbox.Kill(r.ID, "KILL")
	if waitEnd(o, r, o.AfterKill) {
		return resKilled, fmt.Sprintf("%s: killed after its grace of %s; ended %s after TERM", name, g, since(t0))
	}
	return resLeft, fmt.Sprintf("%s: killed after its grace of %s, and had not ended %s after the KILL", name, g, o.AfterKill)
}

// grace is the execution's stop grace from the assignment it holds, as the agent reads it.
func grace(r *state.Record) time.Duration {
	var a nodeproto.Assignment
	if len(r.Assignment) == 0 || json.Unmarshal(r.Assignment, &a) != nil || a.StopGraceMs <= 0 {
		return DefaultGrace
	}
	return time.Duration(a.StopGraceMs) * time.Millisecond
}

// waitEnd waits up to d for the end: exit.json, which the supervisor writes, every Poll; and
// every AskEvery, whether runsc still runs the container, since a supervisor that died earlier
// writes nothing.
func waitEnd(o Options, r *state.Record, d time.Duration) bool {
	dir := filepath.Join(o.Dir, "exec", r.ID)
	var asked time.Time
	for end := time.Now().Add(d); ; time.Sleep(o.Poll) {
		if e, _ := state.ReadExit(dir); e != nil {
			return true
		}
		if now := time.Now(); now.Sub(asked) >= o.AskEvery {
			asked = now
			if st := o.Sandbox.State(r.ID); st == "" || st == "stopped" {
				return true
			}
		}
		if !time.Now().Before(end) {
			return false
		}
	}
}

func since(t time.Time) time.Duration { return time.Since(t).Round(time.Millisecond) }

func orNone(s string) string {
	if s == "" {
		return "unknown container"
	}
	return s
}
