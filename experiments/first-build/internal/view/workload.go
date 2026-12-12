package view

import (
	"fmt"
	"strconv"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/diag"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/evidence"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/runclock"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// Live is what the view reads besides the store: the counted evidence and the damping
// buckets. Either may be nil.
type Live struct {
	Evidence   *evidence.Store
	Buckets    *diag.Buckets
	FlipWindow time.Duration
	// Running is the cluster's running time; backoffs and damping are measured in it. Nil
	// leaves out the waits that need it.
	Running func() runclock.Running
	// Start is when this control plane started, and the restore before it if the store was
	// restored. Heard says whether a node has opened a session since. With both, a decision
	// made before the start about an instance on a node not heard since is shown as not
	// known: it rests on reports this control plane does not hold.
	Start *Start
	Heard func(node string) bool
}

// Start is when this control plane started, as a time and a log index. Reports from before
// it are not kept: they lived in the memory of the control plane that counted them.
type Start struct {
	At    time.Time
	Index rev.Index
	// Restored is when the store was put in place by `nextgen restore`, zero if it never
	// was, and RestoredIndex the backup's last revision.
	Restored      time.Time
	RestoredIndex rev.Index
}

// notKnown is the note for a decision made at idx about an instance on node: empty once the
// node has opened a session since the start, or for a decision made after it.
func (l Live) notKnown(node string, idx rev.Index) string {
	if l.Start == nil || l.Heard == nil || node == "" || l.Start.Index.IsZero() || idx.Compare(l.Start.Index) > 0 || l.Heard(node) {
		return ""
	}
	if !l.Start.Restored.IsZero() && idx.Compare(l.Start.RestoredIndex) <= 0 {
		return fmt.Sprintf("not known since the restore at %s: decided before it, and node %s has not connected since",
			l.Start.Restored.UTC().Format(time.RFC3339), node)
	}
	return fmt.Sprintf("not known since this control plane started at %s: decided before it, on reports that are not kept, and node %s has not connected since",
		l.Start.At.UTC().Format(time.RFC3339), node)
}

// Workload is a workload's view: its revision, readiness from evidence, its instance and
// placement from decisions, its current outcome and its open diagnosis.
type Workload struct {
	Name      string     `json:"name"`
	ID        string     `json:"id"`
	Tenant    string     `json:"tenant"`
	Rev       string     `json:"rev"`
	State     string     `json:"state"`
	Ready     string     `json:"ready"` // ready | not ready | unknown
	Health    *Health    `json:"health,omitempty"`
	Now       string     `json:"now,omitempty"` // "running 9.2 s, not ready (report 0.3 s old, session 1.5.1 seq 18)"
	Instance  *Instance  `json:"instance,omitempty"`
	Outcome   *Outcome   `json:"outcome,omitempty"`
	Diagnosis *Diagnosis `json:"diagnosis,omitempty"`
	Flips     int        `json:"flips"`
	Output    []string   `json:"output,omitempty"` // the last lines the node reported, any generation
	Volumes   []Volume   `json:"volumes,omitempty"`
	// Hold is the workload's own hold while it is held (release 7). It is not Held below,
	// which is about controllers' decision budgets.
	Hold *Hold `json:"hold,omitempty"`

	// Held is one line for each decision a controller would make about the workload now that
	// is held, as "held by controller:NAME's decision budget until T ms on the running clock,
	// in N ms: REASON". The server fills it from the controllers' own evaluation (explain's).
	Held []string `json:"held,omitempty"`
}

// Volume is one volume the workload attaches: its node once fixed, and its state as that node
// last reported it.
type Volume struct {
	Name  string `json:"name"`
	Path  string `json:"path"`
	Class string `json:"class"`
	Size  int64  `json:"size"`
	Node  string `json:"node,omitempty"`
	State string `json:"state,omitempty"` // made | attached | missing | aside; "" before a report
	Error string `json:"error,omitempty"`
}

type Health struct {
	Node       string `json:"node"`
	Session    string `json:"session"`
	Seq        uint64 `json:"seq"`
	AgeMs      int64  `json:"age_ms"`
	UpMs       int64  `json:"up_ms"`
	ReadyForMs int64  `json:"ready_for_ms"`
	State      string `json:"exec_state"`
	IPv4       string `json:"ipv4"`
	OOMKills   int64  `json:"oom_kills"`
	MemoryPeak int64  `json:"memory_peak"`
	Image      string `json:"image_digest"`
}

type Instance struct {
	ID         string            `json:"id"`
	Name       string            `json:"name"`
	Node       string            `json:"node"`
	Generation int64             `json:"generation"`
	State      string            `json:"state"`
	Failures   int64             `json:"failures"`
	BackoffMs  int64             `json:"backoff_ms"`
	RetryInMs  int64             `json:"retry_in_ms,omitempty"` // in backoff: running time until the restart
	Placement  string            `json:"placement"`
	PlacedAt   string            `json:"placed_at"` // the log index of the current placement
	Address    string            `json:"address"`   // its IPv6 address, kept across generations
	LastEnd    map[string]string `json:"last_end,omitempty"`
	// Finished is set for a job whose process exited 0 (state done): "exit 0 after 1.2 s, at
	// 2026-12-11T23:50:01.000Z (index 1.234)".
	Finished string `json:"finished,omitempty"`
	// NotKnown is set while the state above was decided before this control plane started
	// (or before a restore) and the instance's node has not connected since.
	NotKnown string `json:"not_known,omitempty"`
}

type Outcome struct {
	ID        string            `json:"id"`
	Changeset string            `json:"changeset"`
	State     string            `json:"state"`
	TargetRev string            `json:"target_rev"`
	Reason    string            `json:"reason,omitempty"`
	Evidence  map[string]string `json:"evidence,omitempty"`
	DecidedAt string            `json:"decided_at,omitempty"` // the log index of its decision
	// NotKnown is set while the outcome was decided before this control plane started (or
	// before a restore) and the instance's node has not connected since. State is then what
	// was decided then, not what holds now.
	NotKnown string `json:"not_known,omitempty"`
}

// Diagnosis is the open diagnosis, rendered. Line, More and Help come from its stored facts
// only; Live holds what is read now: failures in a row, the next retry, the cause chain and
// whether its end is damped.
type Diagnosis struct {
	ID        string            `json:"id"`
	Code      string            `json:"code"`
	TargetRev string            `json:"target_rev"`
	Facts     map[string]string `json:"facts"`
	Line      string            `json:"line"` // "error[R0105] listener has run ..."
	More      []string          `json:"more,omitempty"`
	Help      string            `json:"help,omitempty"`
	Live      []string          `json:"live,omitempty"`
	Deepest   string            `json:"deepest,omitempty"` // "error[R0102] in api"
	Damped    string            `json:"damped,omitempty"`
	// Declared is the source position kept on the revision the diagnosis is about
	// (TargetRev), as "path:line": the call that declared the object, whatever layer changed
	// it later (plans/stage5.md, slice 3). Empty when no revision up to that one was written
	// with a position: the store keeps the last position on an update written with none.
	Declared string `json:"declared,omitempty"`
	// NotKnown is as an outcome's: the diagnosis was opened before the start or the restore.
	NotKnown string `json:"not_known,omitempty"`
}

// Hold is a held workload's hold (release 7, plans/recoverable.md, B1): its reason, since when
// and who set it, read from the workload's history.
type Hold struct {
	State string `json:"state"` // recovering
	// Since is the commit time of the revision that set the hold, UTC; SinceIndex is that
	// revision's log index, and Rev the revision.
	Since      string `json:"since"`
	SinceIndex string `json:"since_index"`
	Rev        string `json:"rev"`
	By         string `json:"by"` // the actor that wrote that revision, as `history` names it
}

// Line is the hold in words: "recovering since T (index I, rev R), set by A".
func (h Hold) Line() string {
	return fmt.Sprintf("%s since %s (index %s, rev %s), set by %s", h.State, h.Since, h.SinceIndex, h.Rev, h.By)
}

// HoldOf reads a workload's hold, and false when it is not held. The hold began at the oldest
// revision of the newest run of revisions that hold it for the same reason: a change to
// another field while held does not move it, and a hold lifted and set again starts again.
func HoldOf(v store.View, k Kinds, w store.Object) (Hold, bool, error) {
	st := FStr(k.Workload, w, kinds.WorkloadHold)
	if st == "" || st == "none" || w.State == store.Retired {
		return Hold{}, false, nil
	}
	hist, err := v.History(w.ID)
	if err != nil {
		return Hold{}, false, err
	}
	first := w
	for i := len(hist) - 1; i >= 0; i-- {
		h := hist[i]
		if h.Rev.Compare(w.Rev) > 0 {
			continue // after the revision read
		}
		if FStr(k.Workload, h, kinds.WorkloadHold) != st {
			break
		}
		first = h
	}
	out := Hold{State: st, SinceIndex: first.Index.String(), Rev: first.Rev.String(), By: v.ActorName(first.Writer)}
	if ms, err := v.CommitTimeAt(first.Index); err == nil {
		out.Since = store.FormatTime(ms)
	} else {
		out.Since = "index " + first.Index.String()
	}
	return out, true, nil
}

// BuildWorkload reads one workload's view.
func BuildWorkload(v store.View, k Kinds, live Live, w store.Object) (Workload, error) {
	out := Workload{Name: w.Name, ID: w.ID.String(), Rev: w.Rev.String(), State: w.State.String(), Ready: evidence.Unknown}
	if t, err := v.TenantByID(w.Tenant); err == nil {
		out.Tenant = t.Path
	}
	for _, m := range FMounts(k.Workload, w) {
		vol, err := v.Object(w.Tenant, k.Volume.Kind, m.Volume)
		if err != nil {
			continue
		}
		vv := Volume{Name: m.Volume, Path: m.Path, Class: FStr(k.Volume, vol, kinds.VolumeClass), Size: FInt(k.Volume, vol, kinds.VolumeSize)}
		if vv.Node, err = VolumeNode(v, k, vol.ID); err != nil {
			return out, err
		}
		if vv.Node != "" && live.Evidence != nil {
			r := live.Evidence.Volume(vv.Node, vol.ID)
			vv.State, vv.Error = r.State, r.Error
		}
		out.Volumes = append(out.Volumes, vv)
	}
	inst, has, err := InstanceOf(v, k, w.ID)
	if err != nil {
		return out, err
	}
	if has {
		in := &Instance{ID: inst.ID.String(), Name: inst.Name, Node: Str(k.Instance, inst, "node"),
			Generation: Int(k.Instance, inst, "generation"), State: Str(k.Instance, inst, "state"),
			Failures: Int(k.Instance, inst, "failures"), BackoffMs: Int(k.Instance, inst, "backoff_ms"),
			Placement: Str(k.Instance, inst, "placement"), Address: Str(k.Instance, inst, "address")}
		if in.State == "waiting" {
			in.Node = "" // its node was removed; it has none until it is placed again
			out.Now = "waiting for a node with a session"
		}
		if in.State == "backoff" && live.Running != nil {
			if began, err := v.RunningAt(inst.Index); err == nil {
				in.RetryInMs = max(1, began+in.BackoffMs-time.Duration(live.Running()).Milliseconds())
			}
		}
		JSON(k.Instance, inst, "last_end", &in.LastEnd)
		if p, err := v.ObjectByID(ID(k.Instance, inst, "placement")); err == nil {
			in.PlacedAt = p.Index.String()
		}
		if in.State == "done" {
			in.Finished = fmt.Sprintf("exit %s", in.LastEnd["code"])
			if ran, err := strconv.ParseInt(in.LastEnd["ran_ms"], 10, 64); err == nil {
				in.Finished += " after " + diag.Seconds(ran)
			}
			if ms, err := v.CommitTimeAt(inst.Index); err == nil {
				in.Finished += fmt.Sprintf(", at %s (index %s)", store.FormatTime(ms), inst.Index)
			}
		}
		in.NotKnown = live.notKnown(in.Node, inst.Index)
		out.Instance = in
		if live.Evidence != nil {
			h := live.Evidence.Health(inst.ID, in.Generation)
			out.Ready = h.State
			if h.Node != "" {
				out.Health = &Health{Node: h.Node, Session: h.Session.String(), Seq: h.Seq, AgeMs: h.Age.Milliseconds(),
					UpMs: h.Exec.UpMs, ReadyForMs: h.Exec.ReadyForMs, State: h.Exec.State,
					IPv4: h.Exec.IPv4, OOMKills: h.Exec.OOMKills, MemoryPeak: h.Exec.MemoryPeak, Image: h.Exec.ImageDigest}
				if in.State != "waiting" {
					out.Now = nowLine(h)
				}
			}
			out.Flips = live.Evidence.Flips(inst.ID, live.FlipWindow)
			out.Output = live.Evidence.Output(inst.ID)
		}
	} else if w.State == store.Live {
		out.Now = "waiting for a node with a session"
	}
	// The workload's own hold, and what it means for the instance now. A finished job says
	// so in place of the last report.
	if h, held, err := HoldOf(v, k, w); err != nil {
		return out, err
	} else if held && w.State == store.Live {
		out.Hold = &h
		switch in := out.Instance; {
		case in == nil:
			out.Now = "held: none is placed until the hold is lifted"
		case in.State == "placed":
			out.Now = fmt.Sprintf("held: node %s is told to stop generation %d with its stop grace, and has not reported the stop yet; none is placed after it until the hold is lifted",
				in.Node, in.Generation)
		case in.State == "done":
			out.Now = "held: the job is done, and nothing runs"
		default:
			out.Now = fmt.Sprintf("held: generation %d is stopped, and none is placed until the hold is lifted; not failing, not in backoff", in.Generation)
		}
	}
	if in := out.Instance; in != nil && in.State == "done" && out.Hold == nil {
		out.Now = "finished: " + in.Finished + "; the job is not started again until a revision needs a new generation"
	}
	if o, ok, err := CurrentOutcome(v, k, w); err != nil {
		return out, err
	} else if ok {
		oc := &Outcome{ID: o.ID.String(), Changeset: Str(k.Outcome, o, "changeset"), State: Str(k.Outcome, o, "state"),
			TargetRev: Str(k.Outcome, o, "target_rev"), Reason: Str(k.Outcome, o, "reason")}
		JSON(k.Outcome, o, "evidence", &oc.Evidence)
		if oc.State != "progressing" {
			oc.DecidedAt = o.Index.String()
		}
		if in := out.Instance; in != nil {
			oc.NotKnown = live.notKnown(in.Node, o.Index)
		}
		out.Outcome = oc
	}
	dg, ok, err := OpenDiagnosis(v, k, w.ID)
	if err != nil || !ok {
		return out, err
	}
	d := &Diagnosis{ID: dg.ID.String(), Code: Str(k.Diagnosis, dg, "code"), TargetRev: Str(k.Diagnosis, dg, "target_rev"), Facts: Facts(k, dg)}
	if decl, ok := k.Workload.Diagnosis(d.Code); ok {
		r := diag.Render(decl, d.Facts)
		d.Line, d.More, d.Help = r.Line(), r.More, r.Help
	}
	if d.Declared, err = declaredAt(v, w, d.TargetRev, nil); err != nil {
		return out, err
	}
	if in := out.Instance; in != nil {
		d.NotKnown = live.notKnown(in.Node, dg.Index)
		if in.Failures > 0 {
			d.Live = append(d.Live, fmt.Sprintf("failures in a row %d", in.Failures))
		}
		if in.State == "backoff" && in.RetryInMs > 0 {
			d.Live = append(d.Live, fmt.Sprintf("next retry in %s (backoff %s)", diag.Seconds(in.RetryInMs), diag.Seconds(in.BackoffMs)))
		}
	}
	if d.Code == "R0107" {
		causes, deepest := causeChain(v, k, live, w, d.Facts)
		d.Live = append(d.Live, causes...)
		d.Deepest = deepest
		if deepest != "" {
			d.Live = append(d.Live, "deepest known cause: "+deepest)
		}
	}
	if live.Buckets != nil && live.Running != nil {
		// The buckets' times are running times placed on a line by runclock.At.
		now := runclock.At(live.Running())
		if dm := live.Buckets.Damping(w.ID); dm != nil && dm.Code != "" && dm.Code != d.Code {
			d.Damped = fmt.Sprintf("damped: now %s; it replaces %s when the bucket refills, in %s",
				dm.Line, d.Code, diag.Seconds(max(0, dm.EndsAt.Sub(now).Milliseconds())))
		} else if dm != nil && dm.Code == "" && out.Ready == evidence.Ready {
			d.Damped = fmt.Sprintf("damped: ready now for %s; ends when the bucket refills, in %s",
				diag.Seconds(now.Sub(dm.ReadySince).Milliseconds()), diag.Seconds(max(0, dm.EndsAt.Sub(now).Milliseconds())))
		}
	}
	out.Diagnosis = d
	return out, nil
}

// declaredAt is the source position kept on revision rv of object o, as "path:line", or ""
// when that revision holds none or is not found. The current row answers for the current
// revision; any other is read from the object's history, from hist when the caller has read
// it already. A diagnosis holds no position of its own: the revision it is about does.
func declaredAt(v store.View, o store.Object, rv string, hist []store.Object) (string, error) {
	if o.Rev.String() == rv {
		return sourceText(o.Source), nil
	}
	if hist == nil {
		var err error
		if hist, err = v.History(o.ID); err != nil {
			return "", err
		}
	}
	for _, h := range hist {
		if h.Rev.String() == rv {
			return sourceText(h.Source), nil
		}
	}
	return "", nil
}

// sourceText is a source position as "path:line", or "" for none.
func sourceText(s *entry.Source) string {
	if s == nil {
		return ""
	}
	return fmt.Sprintf("%s:%d", s.Path, s.Line)
}

// nowLine is what the latest counted report says: "running 9.2 s, not ready (report 0.3 s
// old, session 1.5.1 seq 18)".
func nowLine(h evidence.Health) string {
	s := h.Exec.State
	if s == "running" {
		s += " " + diag.Seconds(h.Exec.UpMs)
		if h.Exec.Ready {
			s += ", ready for " + diag.Seconds(h.Exec.ReadyForMs)
		} else {
			s += ", not ready"
		}
	}
	stale := ""
	if h.State == evidence.Unknown {
		stale = ", not fresh"
	}
	return fmt.Sprintf("%s (report %s old%s, session %s seq %d)", s, diag.Seconds(h.Age.Milliseconds()), stale, h.Session, h.Seq)
}

// causeChain follows R0107 through calls when read: one "caused by" line per callee, until a
// callee's cause is not R0107, is unknown, or repeats (a cycle).
func causeChain(v store.View, k Kinds, live Live, w store.Object, facts map[string]string) ([]string, string) {
	var lines []string
	deepest := ""
	seen := map[ident.ID]bool{w.ID: true}
	for depth := 0; depth < 16; depth++ {
		id, err := ident.Parse(facts["callee_id"])
		if err != nil {
			return lines, deepest
		}
		name := facts["callee"]
		if seen[id] {
			lines = append(lines, "cycle: "+name+" is already in this chain")
			return lines, deepest
		}
		seen[id] = true
		callee, err := v.ObjectByID(id)
		if err != nil || callee.State == store.Retired {
			lines = append(lines, fmt.Sprintf("caused by %s, which is gone", name))
			return lines, deepest
		}
		dg, ok, err := OpenDiagnosis(v, k, id)
		if err != nil {
			return lines, deepest
		}
		if !ok {
			msg := "not ready"
			if inst, has, _ := InstanceOf(v, k, id); has && live.Evidence != nil {
				if h := live.Evidence.Health(inst.ID, Int(k.Instance, inst, "generation")); h.Node != "" {
					msg = nowLine(h)
				}
			}
			lines = append(lines, fmt.Sprintf("caused by %s: %s, with no diagnosis open", name, msg))
			return lines, deepest
		}
		code := Str(k.Diagnosis, dg, "code")
		f := Facts(k, dg)
		line := "error[" + code + "]"
		if decl, ok := k.Workload.Diagnosis(code); ok {
			line = diag.Render(decl, f).Line()
		}
		lines = append(lines, fmt.Sprintf("caused by %s  (%s)", line, name))
		if code != "R0107" {
			deepest = fmt.Sprintf("error[%s] in %s", code, name)
			return lines, deepest
		}
		facts = f
	}
	return lines, deepest
}
