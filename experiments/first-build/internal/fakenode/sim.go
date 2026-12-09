package fakenode

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"path"
	"slices"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/ident"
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
	// A volume the instance attaches was missing when it started (SyncVolumes).
	MissingVolume ident.ID `json:"missing_volume,omitempty"`
	MissingError  string   `json:"missing_error,omitempty"`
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
		Address: a.Address, IPv4: fakeIPv4(a),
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
	ex.ImageDigest = fakeDigest(a.Image)
	if !r.MissingVolume.IsZero() {
		ex.State = "failed"
		ex.VolumeMissing, ex.VolumeError = r.MissingVolume, r.MissingError
		ex.Output = []string{"not started: " + ex.VolumeError}
		return ex
	}
	if b.Kind == "volmissing" && len(a.Volumes) > 0 {
		// The node cannot find the data of a volume the instance attaches, so the instance is
		// not started.
		ex.State = "failed"
		ex.VolumeMissing = a.Volumes[0].Volume
		ex.VolumeError = "no LV for the volume in the node's volume group"
		ex.Output = []string{"not started: " + ex.VolumeError}
		return ex
	}
	if b.Kind == "nostart" {
		// The runtime refuses the instance before its process runs, as runsc does for a
		// command that is not in the image.
		ex.State = "failed"
		ex.StartError = fmt.Sprintf("running container: starting container: %s: executable file not found in $PATH", process(a))
		ex.Output = []string{"start failed: " + ex.StartError}
		return ex
	}
	procStart := r.Start.Add(pull)
	up := d - pull

	// The natural exit, then the first control-log exit at or after the process started.
	exitAt, code, oom := time.Duration(-1), 0, false
	var declared []int
	for _, pt := range a.Ports {
		declared = append(declared, pt.Port)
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

	// Which ports the process listens on, and whether the declared ones accept at u.
	listen := declared
	if b.Kind == "listen" || b.Kind == "listen4" {
		listen = []int{b.Port}
	}
	for _, p := range listen {
		ex.Listening = append(ex.Listening, p)
		if b.Kind == "listen4" {
			out = append(out, fmt.Sprintf("listening on 0.0.0.0:%d", p))
		} else {
			out = append(out, fmt.Sprintf("listening on :%d", p))
		}
	}

	// Readiness: up at least MinUp and every declared port accepting.
	var ready, ever bool
	var readyFor, maxFor time.Duration
	from := minUp // when continuous readiness starts, for the behaviours that are ready once and stay so
	never := false
	switch b.Kind {
	case "listen":
		never = len(declared) > 0 && !slices.Equal(declared, []int{b.Port})
	case "listen4":
		never = len(declared) > 0 // the probe at the IPv6 address never completes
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
	for _, port := range declared {
		var acc bool
		switch {
		case exited:
		case b.Kind == "listen":
			acc = port == b.Port
		case never:
		case b.Kind == "flap":
			acc = u < minUp || ready
		case b.Kind == "waitfor":
			acc = ready
		case b.Kind == "late":
			acc = u >= b.D
		default:
			acc = true
		}
		pr := nodeproto.PortResult{Port: port, Accepting: acc}
		if !pr.Accepting {
			pr.Error = fmt.Sprintf("dial tcp [%s]:%d: connect: connection refused", a.Address, port)
			pr.IPv4Accepting = b.Kind == "listen4" && port == b.Port && !exited
		}
		ex.PortsAccepting = append(ex.PortsAccepting, pr)
	}
	// childoom:M: while ready, a child is killed for memory every M; the main process runs on.
	if b.Kind == "childoom" && ready && b.D > 0 {
		if n := int64((u - from) / b.D); n > 0 {
			ex.OOMKills, ex.SinceOOMMs = n, ms(u-from-time.Duration(n)*b.D)
			out = append(out, fmt.Sprintf("a child process was killed for memory (%d so far)", n))
		}
	}
	ex.Ready, ex.ReadyForMs, ex.EverReady, ex.MaxReadyForMs = ready, ms(readyFor), ever, ms(maxFor)
	if ever && !exited {
		out = append(out, "ready")
	}
	if exited {
		ex.State = "exited"
		ex.Exit = &nodeproto.Exit{Code: code, OOMKilled: oom, Process: process(a), RanMs: ms(exitAt)}
		if code == 137 {
			ex.Exit.Signal = 9
		}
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

// fakeDigest is the digest the fake node reports for an image: the SHA-256 of its name.
func fakeDigest(image string) string {
	s := sha256.Sum256([]byte(image))
	return "sha256:" + hex.EncodeToString(s[:])
}

// fakeIPv4 is the instance's node-local IPv4 address, from the fake pool 10.88.0.0/16, chosen
// from the instance's identity so that it is kept across generations and restarts.
func fakeIPv4(a nodeproto.Assignment) string {
	s := sha256.Sum256(a.Instance[:])
	return fmt.Sprintf("10.88.%d.%d", s[0], max(s[1], 2))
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
