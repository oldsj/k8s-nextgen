package controllers

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"sort"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/diag"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/evidence"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/runclock"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// Why a controller has not acted (ADR 0030; plans/controllers.md, slice 3). For one object,
// explain asks every controller that acts on its kind, in the derived order, three things:
//
//   - from the store: the controller's last decision about the object, with its cause;
//   - evaluated now: the controller's own function, run on the object at explain's read point
//     with the current reports, and not applied. It would decide, or it has nothing to do, or
//     it waits, on a read it declared or on a due time;
//   - from this run's memory, and marked so: a pending or running invocation, the last
//     invocation, a failed one with its error, and the due time registered.
//
// The second is why the answer does not depend on what this run remembers: a controller that
// has written nothing has left nothing in the store, and memory is empty after a restart.

// evaluation is what a controller's function said when it was evaluated and not applied.
type evaluation struct {
	decides []string // the reason of each decision it would propose
	// decisions are those decisions whole, with their rows, and withheld each one a hold
	// kept back (plans/what-if.md, W1). Explain prints the reasons alone.
	decisions []admission.Decision
	withheld  []admission.Decision
	steps     []string   // each step outside the store it would take (outside)
	holds     []hold     // each decision it would not propose now, and until when (hold.go)
	dues      []wait     // the due times it would register
	reads     []readWait // the declared reads it waits on
	idle      []string   // why it has nothing to do
	bad       []string   // a wait on something its declaration does not list
	buckets   *diag.Buckets
	healths   []evidence.Health // each report of readiness it read: the answer rests on them
}

// readWait is a wait that a change to a declared read ends: no time is set for it.
type readWait struct {
	read string // as the declaration names it
	what string // what is waited for, and what ends the wait
}

// keepOpen is the view of an evaluation: explain's own view, which explain closes.
type keepOpen struct{ store.View }

func (keepOpen) Close() error { return nil }

// nothing ends an invocation that has nothing to do, and says why. Only an evaluation keeps
// the reason.
func (in *invocation) nothing(format string, a ...any) error {
	if in.dry != nil {
		in.dry.idle = append(in.dry.idle, fmt.Sprintf(format, a...))
	}
	return nil
}

// waitRead ends an invocation that waits, with no due time, for a change to a row the
// controller declared it reads: kind.field, or the row's existence and state when field is
// kinds.FieldState. what says what is waited for. The declaration is what invokes the
// controller again; this only names the read, for explain.
func (in *invocation) waitRead(kind, field, format string, a ...any) error {
	if in.dry == nil {
		return nil
	}
	name := kind + "." + field
	switch {
	case kind == kinds.AnyKind && field == kinds.FieldState:
		name = "the existence and state of an object of any kind"
	case field == kinds.FieldState:
		name = "the existence and state of a " + kind
	}
	d := in.ctl.decl
	if !d.ReadsField(kind, field, true) && !d.ReadsField(kind, field, false) {
		in.dry.bad = append(in.dry.bad, name)
	}
	in.dry.reads = append(in.dry.reads, readWait{read: name + ", a read it declared", what: fmt.Sprintf(format, a...)})
	return nil
}

// waitObs is waitRead for an observation the controller declared, such as node.session.
func (in *invocation) waitObs(name, format string, a ...any) error {
	if in.dry == nil {
		return nil
	}
	if !slices.Contains(in.ctl.decl.Observes, name) {
		in.dry.bad = append(in.dry.bad, name)
	}
	in.dry.reads = append(in.dry.reads, readWait{read: name + ", an observation it declared", what: fmt.Sprintf(format, a...)})
	return nil
}

// orRead adds a second read that also ends the wait the invocation just named: a row the
// controller declared it reads, by kind and field.
func (in *invocation) orRead(kind, field string) {
	if in.dry == nil || len(in.dry.reads) == 0 {
		return
	}
	name := kind + "." + field
	if field == kinds.FieldState {
		name = "the existence and state of a " + kind
	}
	if d := in.ctl.decl; !d.ReadsField(kind, field, true) && !d.ReadsField(kind, field, false) {
		in.dry.bad = append(in.dry.bad, name)
	}
	w := &in.dry.reads[len(in.dry.reads)-1]
	w.read += ", or to " + name + ", a read it declared"
}

// outside says whether the invocation takes a step outside the store now: it asks an outside
// system, or makes a write that is not a decision. An evaluation takes none, and keeps what
// the step is as its answer. It is the one place such a step is not taken.
func (in *invocation) outside(format string, a ...any) bool {
	if in.dry != nil {
		in.dry.steps = append(in.dry.steps, fmt.Sprintf(format, a...))
		return false
	}
	return true
}

// waitLive ends an invocation that waits, with no due time, for a person to say that this
// restored control plane is the live one (restore.Held). The lift invokes the controller.
func (in *invocation) waitLive(format string, a ...any) error {
	if in.dry != nil {
		in.dry.reads = append(in.dry.reads, readWait{what: fmt.Sprintf(format, a...),
			read: "the hold of a restored control plane, which a person ends with `nextgen restore live`; that invokes this controller"})
	}
	return nil
}

// period is the due time of a check on a declared period (plans/controllers.md, decision 7,
// form 3): the running time of the anchor entry, in ms, plus the smallest whole number of
// periods that lies after now. passed says that the due time this run registered for the
// check has passed and no invocation has run since: the check is due now.
//
// After a restart nothing is registered and the running clock starts at the last entry's
// time, so the next check is the first boundary after that: never earlier than it was.
func (in *invocation) period(anchorMs int64, p time.Duration, kind, field string) (next time.Duration, passed bool) {
	now := time.Duration(in.running())
	a := time.Duration(anchorMs) * time.Millisecond
	p = max(p, time.Millisecond)
	next = a + max((now-a)/p+1, 1)*p
	if w := in.prev; w != nil && w.kind == kind && w.field == field && w.form == "period" && w.at <= now && w.at > a {
		passed = true
	}
	return next, passed
}

// buckets are the damping buckets the invocation reads and writes: a copy when it is only
// evaluated, so that explain changes nothing.
func (in *invocation) buckets() *diag.Buckets {
	if in.dry == nil {
		return in.c.o.Buckets
	}
	if in.dry.buckets == nil {
		in.dry.buckets = in.c.o.Buckets.Clone(in.obj)
	}
	return in.dry.buckets
}

// Explain answers, for the object id, why each controller that acts on its kind has or has
// not acted. It reads the store only through v, which the caller closes, and it changes
// nothing: no decision is proposed, no due time or observation is registered, and no damping
// bucket is touched. may is the reader's scope, as the decisions route gives it (internal/api,
// scope.go): a last decision's cause that names an object of a tenant may refuses names no
// identity (view.CauseIn). A nil may reads every tenant.
func (c *Controllers) Explain(ctx context.Context, v store.View, id ident.ID, may func(tenant ident.ID) bool) (*view.ControllerSection, error) {
	r := c.rt
	if c.ctx == nil {
		return nil, nil // the controllers have not started
	}
	o, err := v.ObjectByID(id)
	if err != nil {
		return nil, err
	}
	kr, err := c.kindRev(v, o.KindRev)
	if err != nil {
		return nil, err
	}
	now := time.Duration(c.running())
	sec := &view.ControllerSection{ReadIndex: v.Index().String(), RunningMs: now.Milliseconds(), Controllers: []view.ControllerAnswer{}}
	if ms, err := v.CommitTimeAt(v.Index()); err == nil {
		sec.ReadTime = store.FormatTime(ms)
	}
	var notAtRest []string
	r.mu.Lock()
	standing := r.feedStop != nil // the change feed stands still on a change
	fed, feeding := r.fed, r.feeding
	r.mu.Unlock()
	// A feed that holds changes it has not handed over is behind the read point: an object
	// whose controller would decide may only be waiting for one of them.
	behind := ""
	if !standing && feeding && fed.Compare(v.Index()) < 0 {
		behind = fmt.Sprintf("the change feed is behind: it has handed over the changes up to %s, and this read is at %s", fed, v.Index())
		sec.Runtime = append(sec.Runtime, behind+". The controllers have not yet been invoked for the changes between")
	}
	soonest := time.Duration(-1) // the soonest due time any controller waits for
	for place, name := range r.places {
		ctl := r.byName[name]
		if ctl == nil || !ctl.decl.ActsOnKind(kr.Name, kr.Class == kinds.Declared) {
			continue
		}
		a := view.ControllerAnswer{Controller: ctl.p.Controller, Place: place + 1, Now: []string{}}

		// From the store: its last decision about the object.
		cid, err := c.o.Admit.ControllerID(v, ctl.p.Controller)
		if err != nil {
			return nil, err
		}
		// One row of the read's budget, however many decisions the controller has made about
		// the object.
		var last *store.DecisionRecord
		recs, err := v.Decisions(rev.Index{}, store.DecisionFilter{Target: id, Controller: cid, Newest: true}, 1)
		if err != nil {
			return nil, err
		}
		if len(recs) > 0 {
			last = &recs[0]
		}
		if last != nil {
			a.Last = &view.DecisionFact{Index: last.Index.String(), Controller: ctl.p.Controller, Reason: last.Reason, Rows: last.Rows}
			a.LastCause = view.CauseIn(v, *last, may)
		}

		// Evaluated now, and not applied.
		ev := &evaluation{}
		in := &invocation{c: c, ctx: ctx, ctl: ctl, obj: id, trig: entry.Trigger{Kind: "explain"}, at: v.Index(),
			v: view.NewDeclared(keepOpen{v}, ctl.decl.Declaration), dry: ev}
		// The due time this run registered, as an invocation would find it: a check on a
		// period is due once that time has passed (period).
		r.mu.Lock()
		if w := r.waits[pair{ctl.name, id}]; w != nil {
			in.prev = &wait{at: w.at, kind: w.kind, field: w.field, form: w.form, reason: w.reason}
		}
		r.mu.Unlock()
		if in.o, err = in.v.ObjectByID(id); err == nil {
			err = c.call(in)
		}
		if errors.Is(err, errHeld) {
			err = nil // the hold is the answer
		}
		vs := in.v.Violations()
		switch {
		case err != nil:
			a.Answer = "failed"
			a.Now = append(a.Now, "it could not be evaluated: "+oneLine(err))
		case len(vs) > 0:
			a.Answer = "failed"
			a.Now = append(a.Now, fmt.Sprintf("error[%s] it would read %s, which its declaration does not list: an invocation would fail and propose nothing",
				CodeUndeclaredRead, strings.Join(vs, ", ")))
		case len(ev.bad) > 0:
			a.Answer = "failed"
			a.Now = append(a.Now, fmt.Sprintf("it waits on %s, which its declaration does not list: nothing would end that wait", strings.Join(ev.bad, ", ")))
		case len(ev.holds) > 0:
			// A decision it would make and not propose: held, with the time the hold ends. It
			// is computed from the store's decisions, so it reads the same after a restart.
			a.Answer = "held"
			for _, d := range ev.decides {
				a.Now = append(a.Now, "it would decide: "+d)
			}
			for _, h := range ev.holds {
				a.Now = append(a.Now, heldLine(h, now))
				if soonest < 0 || h.until < soonest {
					soonest = h.until
				}
			}
		case len(ev.decides)+len(ev.steps) > 0:
			a.Answer = "decide"
			for _, d := range ev.decides {
				a.Now = append(a.Now, "it would decide: "+d)
			}
			for _, s := range ev.steps {
				a.Now = append(a.Now, "it would take a step outside the store, which an evaluation does not take: "+s)
			}
		case len(ev.dues)+len(ev.reads) > 0:
			a.Answer = "waiting"
		default:
			a.Answer = "nothing"
			why := strings.Join(ev.idle, "; ")
			if why == "" {
				why = "its function returned no decision and no wait"
			}
			a.Now = append(a.Now, "nothing to do: "+why)
		}
		p := pair{ctl.name, id}
		if a.Answer == "decide" || a.Answer == "waiting" || a.Answer == "held" {
			// A due time computed from a report is computed once, by the invocation that read the
			// report, and registered. That one is named: computed again here it would move with
			// the clock. With none registered the one computed now is named, and the memory
			// lines say that nothing is registered.
			r.mu.Lock()
			if rw := r.waits[p]; rw != nil && rw.form == "report" {
				for i := range ev.dues {
					if d := &ev.dues[i]; d.form == "report" && d.kind == rw.kind && d.field == rw.field {
						d.at = rw.at
					}
				}
			}
			r.mu.Unlock()
			sort.SliceStable(ev.dues, func(i, j int) bool { return ev.dues[i].at < ev.dues[j].at })
			for _, w := range ev.dues {
				a.Now = append(a.Now, dueLine(w, now))
				if soonest < 0 || w.at < soonest {
					soonest = w.at
				}
			}
			for _, w := range ev.reads {
				a.Now = append(a.Now, fmt.Sprintf("waiting %s. No due time: the wait ends with a change to %s", w.what, w.read))
			}
		}

		// From this run's memory.
		r.mu.Lock()
		st := r.objs[id]
		busy := false
		if st != nil {
			if t, ok := st.pending[ctl.name]; ok {
				busy = true
				a.Memory = append(a.Memory, "an invocation is pending, triggered by "+t.String())
			}
			if st.running && st.current == ctl.name {
				busy = true
				a.Memory = append(a.Memory, "its invocation is running now")
			}
			if l, ok := st.last[ctl.name]; ok {
				a.Memory = append(a.Memory, fmt.Sprintf("last invoked by %s; it read at %s, as invocation %d for this object", l.trig, l.at, l.seq))
			}
		}
		f := r.lastFail[p]
		if f != nil {
			next := "It is not tried again until its next trigger"
			if f.again {
				next = "It is tried again by itself, at most 5 s apart"
			}
			a.Memory = append(a.Memory, fmt.Sprintf("its last invocation failed at %s (failures in a row: %d): %s. %s",
				f.at.UTC().Format("15:04:05"), f.tries, f.text, next))
		}
		if h := r.holds[p]; h != nil {
			a.Memory = append(a.Memory, fmt.Sprintf("a decision is held by %s, since %d ms on the running clock, at %s in this run: %s",
				h.why, h.since.Milliseconds(), invocations(h.times), h.reason))
		}
		w := r.waits[p]
		if w != nil {
			held := w.kind
			if w.field != "" {
				held += "." + w.field
			}
			a.Memory = append(a.Memory, fmt.Sprintf("the due time registered for it is %d ms on the running clock (%s, %s form)", w.at.Milliseconds(), held, w.form))
		}
		r.mu.Unlock()
		// The reports the answer rests on: when each goes stale, which invokes the controller.
		for _, h := range ev.healths {
			if h.State != evidence.Unknown {
				a.Memory = append(a.Memory, reportLine(h, now))
			}
		}
		// A decision held by damping: the diagnoses controller's, about a workload. The bucket
		// is this run's memory, loaded from the store's diagnoses when memory has none.
		if ctl.name == "diagnoses" {
			// The bucket's level, read and not changed: the evaluation above used a copy.
			if lv, ok := c.o.Buckets.Level(id, runclock.At(c.running())); ok && lv >= float64(c.o.Buckets.Size) {
				// A full bucket holds nothing back: no line.
			} else if ok {
				a.Memory = append(a.Memory, fmt.Sprintf("its damping bucket holds %.2f of %d: an end or a replacement of its diagnosis needs two", lv, c.o.Buckets.Size))
			} else if kr.Name == "workload" && o.State != store.Retired {
				a.Memory = append(a.Memory, "its damping bucket is not loaded: this run has not invoked this controller for it. Its next invocation rebuilds the bucket from the store's diagnoses")
			}
			if dm := c.o.Buckets.Damping(id); dm != nil {
				what := "the end of its diagnosis"
				if dm.Code != "" {
					what = "the replacement of its diagnosis by " + dm.Code
				}
				left := dm.EndsAt.Sub(runclock.At(c.running())).Milliseconds()
				a.Memory = append(a.Memory, fmt.Sprintf("a decision is held by damping: %s waits until the damping bucket holds two, in %d ms", what, max(left, 0)))
			}
		}
		// A held decision waits for its due time as a wait does.
		owed := len(ev.dues) > 0 || a.Answer == "held"
		switch {
		case busy || f != nil:
		case standing && (a.Answer == "decide" || (owed && w == nil)):
			a.Memory = append(a.Memory, "no invocation is pending or running for it: the change feed stands still (above), so a change that would invoke it may not have been handed over")
		case behind != "" && (a.Answer == "decide" || (owed && w == nil)):
			a.Memory = append(a.Memory, "no invocation is pending or running for it: "+behind+", so a change that would invoke it may not have been handed over yet. That is not a sign that a trigger was missed; if it stays so once the feed has caught up, `nextgen audit` finds it")
		case a.Answer == "decide":
			a.Memory = append(a.Memory, "no invocation is pending or running for it. If that stays so, a trigger was missed: `nextgen audit` finds it and makes the decision")
		case owed && w == nil:
			a.Memory = append(a.Memory, "no due time is registered for it. If that stays so, a trigger was missed: `nextgen audit` finds it")
		}
		switch {
		case f != nil:
			notAtRest = append(notAtRest, ctl.p.Controller+" failed")
		case a.Answer == "failed":
			notAtRest = append(notAtRest, ctl.p.Controller+" cannot be evaluated")
		case a.Answer == "decide":
			notAtRest = append(notAtRest, ctl.p.Controller+" would decide")
		case a.Answer == "held":
			notAtRest = append(notAtRest, ctl.p.Controller+" has a decision held by "+ev.holds[0].why)
		case len(ev.reads) > 0:
			notAtRest = append(notAtRest, ctl.p.Controller+" waits on a declared read")
		}
		sec.Controllers = append(sec.Controllers, a)
	}

	// A workload whose placed instance has no fresh report: what it runs now is not known,
	// whatever each controller has left to do. The summary says so, at rest or not. It is not
	// a line marked as this run's memory: it is what a person must read with "at rest".
	unjudged := ""
	if kr.Name == "workload" && c.o.Evidence != nil {
		if inst, has, err := view.InstanceOf(v, c.k, id); err == nil && has && view.Str(c.k.Instance, inst, "state") == "placed" {
			gen, node := view.Int(c.k.Instance, inst, "generation"), view.Str(c.k.Instance, inst, "node")
			if h := c.o.Evidence.Health(inst.ID, gen); h.State == evidence.Unknown {
				// One wording for no report since the start and for a stale one: which of the
				// two is this run's memory, and the summary reads the same across a restart.
				unjudged = fmt.Sprintf("This run holds no fresh report about %s: none has been counted since the start, or the last one is stale. What the instance does now is not known until node %s reports",
					inst.Name, node)
			}
		}
	}

	// What concerns the whole runtime, or this object and no one controller.
	r.mu.Lock()
	st := r.objs[id]
	sec.Quiescent = st == nil || (len(st.pending) == 0 && !st.running && !st.queued)
	wall := time.Now()
	if f := r.feedStop; f != nil {
		sec.Runtime = append(sec.Runtime, f.line(wall))
		notAtRest = append(notAtRest, "the change feed stands still")
	}
	if f := r.feedLast; f != nil && f.row == id {
		sec.Runtime = append(sec.Runtime, "about this object: "+f.line(wall))
	}
	if r.scanNotRun != "" {
		sec.Runtime = append(sec.Runtime, fmt.Sprintf("the last audit scan that ended without a verdict (%d so far), %s", r.scansNotRun, r.scanNotRun))
	}
	r.mu.Unlock()
	if !sec.Quiescent {
		notAtRest = append([]string{"an invocation is pending or running"}, notAtRest...)
	}
	sec.AtRest = len(notAtRest) == 0
	switch {
	case sec.AtRest && soonest >= 0:
		sec.Summary = fmt.Sprintf("at rest until a due time: no invocation is pending or running for it, and every controller has nothing to do or waits for a due time, the soonest at %d ms on the running clock",
			soonest.Milliseconds())
	case sec.AtRest:
		sec.Summary = "at rest: no invocation is pending or running for it, and every controller has nothing to do"
	default:
		sec.Summary = "not at rest: " + strings.Join(notAtRest, "; ")
	}
	if unjudged != "" {
		sec.Summary += ". " + unjudged
	}
	return sec, nil
}

// invocations is a count of invocations in words.
func invocations(n int) string {
	if n == 1 {
		return "1 invocation"
	}
	return fmt.Sprintf("%d invocations", n)
}

// dueLine is one due time as a person reads it: what holds it, when, and why.
func dueLine(w wait, now time.Duration) string {
	held := w.kind
	if w.field != "" {
		held += "." + w.field
	}
	left := (w.at - now).Milliseconds()
	when := fmt.Sprintf("in %d ms", left)
	if left <= 0 {
		when = fmt.Sprintf("%d ms ago, so its invocation is due", -left)
	}
	return fmt.Sprintf("waiting until %d ms on the running clock, %s (the due time of %s, %s form): %s. The due time ends the wait, or an earlier change to a read it declared",
		w.at.Milliseconds(), when, held, w.form, w.reason)
}

// reportLine says, for one fresh report of readiness an evaluation read, how long the answer
// may rest on it: a counted report goes stale at a known moment unless a fresher one is
// counted first, and the controllers that read it are invoked then. A stale report, or none,
// is said in the controller's own answer and in the section's summary.
func reportLine(h evidence.Health, now time.Duration) string {
	at := now + time.Until(h.StaleAt)
	return fmt.Sprintf("the report it read (node %s, session %s, report %d) goes stale at %d ms on the running clock, in %d ms, unless the node reports before. This controller is invoked then",
		h.Node, h.Session, h.Seq, at.Milliseconds(), max(time.Until(h.StaleAt).Milliseconds(), 0))
}
