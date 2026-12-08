package fakenode

import (
	"fmt"
	"path"
	"slices"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

const mib = 1 << 20

// Times are the fake node's built-in times, already divided by the time scale. A record keeps
// the ones it started with, so an instance adopted under another scale evaluates as it began.
type Times struct {
	PullMs        int64 `json:"pull_ms"`
	MinUpMs       int64 `json:"min_up_ms"`
	ExitOnStartMs int64 `json:"exit_on_start_ms"`
}

// record is one instance's current execution, as kept in instances.json.
type record struct {
	Assignment nodeproto.Assignment `json:"assignment"`
	Behaviour  string               `json:"behaviour"`
	Start      time.Time            `json:"start"` // wall time the execution was assigned; the pull starts then
	Times      Times                `json:"times"`
	StoppedAt  *time.Time           `json:"stopped_at"`
	StopSent   bool                 `json:"stop_sent"` // a report showing it stopped went out
}

// exitEvent is one line of control.log: the workload's process exits with Code at At.
type exitEvent struct {
	Workload string
	Code     int
	At       time.Time
}

// evalCtx is what evaluating one record needs beyond the record: the control events, and the
// node's other records for waitfor.
type evalCtx struct {
	events []exitEvent
	byName map[string]*record // workload name to its record
	depth  int
}

func ms(d time.Duration) int64 { return d.Milliseconds() }

// eval gives the execution's state at wall time now. It is pure.
func (c evalCtx) eval(r *record, now time.Time) nodeproto.Execution {
	if r.StoppedAt != nil && now.After(*r.StoppedAt) {
		e := c.eval(&record{Assignment: r.Assignment, Behaviour: r.Behaviour, Start: r.Start, Times: r.Times}, *r.StoppedAt)
		e.State, e.Ready, e.ReadyForMs = "stopped", false, 0
		e.PortsAccepting, e.Listening = []nodeproto.PortResult{}, []int{}
		e.Output = tail(append(e.Output, "stopped by the node"))
		return e
	}
	a := r.Assignment
	b, err := ParseBehaviour(r.Behaviour)
	if err != nil {
		b = Behaviour{Text: "ok", Kind: "ok"}
	}
	pull := time.Duration(r.Times.PullMs) * time.Millisecond
	minUp := time.Duration(r.Times.MinUpMs) * time.Millisecond
	early := time.Duration(r.Times.ExitOnStartMs) * time.Millisecond
	ex := nodeproto.Execution{
		Instance: a.Instance, Generation: a.Generation, MemoryLimit: a.Memory,
		PortsAccepting: []nodeproto.PortResult{}, Listening: []int{}, Output: []string{},
	}
	d := now.Sub(r.Start)
	if d < pull {
		ex.State = "pulling"
		ex.Output = []string{"pulling " + a.Image}
		return ex
	}
	if b.Kind == "fail" {
		ex.State = "failed"
		ex.PullError = fmt.Sprintf("failed to resolve reference %q: %s: not found", a.Image, a.Image)
		ex.Output = []string{"pulling " + a.Image, "pull failed: " + ex.PullError}
		return ex
	}
	procStart := r.Start.Add(pull)
	up := d - pull

	// The natural exit, then the first control-log exit at or after the process started.
	exitAt, code, oom := time.Duration(-1), 0, false
	declared := 0
	if a.Port != nil {
		declared = *a.Port
	}
	peak := min(int64(8*mib), a.Memory)
	if a.Memory <= 0 {
		peak = 8 * mib
	}
	out := []string{"started " + process(a)}
	switch b.Kind {
	case "exit":
		exitAt, code = early, b.Code
		out = append(out, fmt.Sprintf("fatal: exiting with code %d", b.Code))
	case "needenv":
		if _, ok := a.Env[b.Var]; !ok {
			exitAt, code = early, 1
			out = append(out, "fatal: environment variable "+b.Var+" is not set")
		}
	case "oom":
		peak = b.MiB * mib
		if a.Memory > 0 && peak > a.Memory {
			exitAt, code, oom, peak = early, 137, true, a.Memory
			out = append(out, fmt.Sprintf("allocating %d MiB", b.MiB))
		}
	case "crashready":
		exitAt, code = minUp+b.D, 1
	}
	for _, ev := range c.events {
		if ev.Workload != a.WorkloadName || ev.At.Before(procStart) {
			continue
		}
		if at := ev.At.Sub(procStart); exitAt < 0 || at < exitAt {
			exitAt, code, oom = at, ev.Code, false
		}
	}
	u := up // the process's own time, frozen at its exit
	exited := exitAt >= 0 && up >= exitAt
	if exited {
		u = exitAt
	}
	ex.UpMs = ms(u)
	ex.MemoryPeak = peak

	// Which ports the process listens on, and whether the declared one accepts at u.
	listen := declared
	if b.Kind == "listen" {
		listen = b.Port
	}
	if listen != 0 {
		ex.Listening = []int{listen}
		out = append(out, fmt.Sprintf("listening on :%d", listen))
	}

	// Readiness: up at least MinUp and every declared port accepting.
	var ready, ever bool
	var readyFor, maxFor time.Duration
	from := minUp // when continuous readiness starts, for the behaviours that are ready once and stay so
	never := false
	switch b.Kind {
	case "listen":
		never = declared != 0 && b.Port != declared
	case "late":
		from = max(minUp, b.D)
	case "flap":
		if u >= minUp {
			k := u - minUp
			ph := k % (b.A + b.B)
			ready, ever = ph < b.A, true
			if ready {
				readyFor = ph
			}
			maxFor = min(k, b.A)
		}
	case "waitfor":
		if c.depth < 8 {
			if w, ok := c.byName[b.Workload]; ok {
				cc := c
				cc.depth++
				we := cc.eval(w, now)
				if u >= minUp && we.Ready {
					ready, ever = true, true
					readyFor = min(u-minUp, time.Duration(we.ReadyForMs)*time.Millisecond)
					maxFor = readyFor
				}
			}
		}
		if !ready {
			out = append(out, "waiting for "+b.Workload)
		}
	}
	if b.Kind != "flap" && b.Kind != "waitfor" && !never && u >= from {
		ready, ever, readyFor, maxFor = true, true, u-from, u-from
		if exited && exitAt <= from {
			ready, ever, readyFor, maxFor = false, false, 0, 0
		}
	}
	if exited {
		ready, readyFor = false, 0
	}
	if declared != 0 {
		var acc bool
		switch {
		case exited, never:
		case b.Kind == "flap":
			acc = u < minUp || ready
		case b.Kind == "waitfor":
			acc = ready
		case b.Kind == "late":
			acc = u >= b.D
		default:
			acc = true
		}
		pr := nodeproto.PortResult{Port: declared, Accepting: acc}
		if !pr.Accepting {
			pr.Error = fmt.Sprintf("dial tcp 127.0.0.1:%d: connect: connection refused", declared)
		}
		ex.PortsAccepting = []nodeproto.PortResult{pr}
	}
	ex.Ready, ex.ReadyForMs, ex.EverReady, ex.MaxReadyForMs = ready, ms(readyFor), ever, ms(maxFor)
	if ever && !exited {
		out = append(out, "ready")
	}
	if exited {
		ex.State = "exited"
		ex.Exit = &nodeproto.Exit{Code: code, OOMKilled: oom, Process: process(a), RanMs: ms(exitAt)}
		if oom {
			out = append(out, fmt.Sprintf("killed: out of memory at its limit of %d MiB", a.Memory/mib))
		} else {
			out = append(out, fmt.Sprintf("exited with code %d", code))
		}
	} else {
		ex.State = "running"
	}
	ex.Output = tail(out)
	return ex
}

func process(a nodeproto.Assignment) string {
	if len(a.Command) > 0 && a.Command[0] != "" {
		return path.Base(a.Command[0])
	}
	return a.WorkloadName
}

func tail(s []string) []string {
	if len(s) > 5 {
		s = s[len(s)-5:]
	}
	return slices.Clone(s)
}
