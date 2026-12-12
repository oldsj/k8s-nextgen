package controllers

import (
	"encoding/json"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/evidence"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// reconcileOutcome is controller:outcomes for one workload, or one retiring object of any kind:
//   - the current revision's progressing outcome converges on one counted, fresh report showing
//     the instance ready for the settle time, at a generation that runs that revision;
//   - a retired object's delete outcome converges once the tombstone is written;
//   - a progressing outcome not converged by the progress deadline fails, copying the open
//     diagnosis (its identity, code and facts), or saying what evidence is missing; a delete's
//     fails saying what still holds the object (failDelete).
//
// An outcome never changes once decided: only a progressing one is written.
func (c *Controllers) reconcileOutcome(in *invocation) error {
	v, w, wid := store.View(in.v), in.o, in.obj
	if w.State == store.Retired {
		if err := c.convergeDelete(in, w); err != nil {
			return err
		}
		in.buckets().Forget(wid)
		return nil
	}
	k := c.k
	if w.State == store.Retiring {
		return c.failDelete(in, w)
	}
	if w.Kind != k.Workload.Kind {
		// A live object of another kind: its outcome converged at commit.
		return in.nothing("%s is live and is not a workload: its outcome converged when its changeset committed", w.Name)
	}
	out, ok, err := view.CurrentOutcome(v, k, w)
	if err != nil {
		return err
	}
	if !ok {
		return in.nothing("revision %s of %s has no outcome", w.Rev, w.Name)
	}
	if st := view.Str(k.Outcome, out, "state"); st != "progressing" {
		return in.nothing("the outcome of revision %s of %s is %s, and a decided outcome never changes", view.Str(k.Outcome, out, "target_rev"), w.Name, st)
	}
	inst, has, err := view.InstanceOf(v, k, wid)
	if err != nil {
		return err
	}
	// A held workload's revision converges once no execution of it runs: the instance is
	// held, or a job is done, or none was ever placed (release 7). Until then a ready report
	// converges nothing: it is about the generation being stopped.
	hold := view.FStr(k.Workload, w, kinds.WorkloadHold)
	held := hold != "" && hold != "none"
	if held {
		st := view.Str(k.Instance, inst, "state")
		if !has || st == "held" || st == "done" {
			what := "none was placed"
			if has {
				what = fmt.Sprintf("instance %s is %s at generation %d on %s", inst.Name, st, view.Int(k.Instance, inst, "generation"), view.Str(k.Instance, inst, "node"))
			}
			d := admission.Decision{Tenant: w.Tenant, RequestID: ident.New(), Target: wid,
				Reason: fmt.Sprintf("%s: held (%s); %s", w.Name, hold, what),
				Rows: []admission.DecisionRow{{Op: "update", Kind: "outcome", ID: out.ID, Prev: out.Rev, Fields: map[string]json.RawMessage{
					"state": raw("converged"), "evidence": raw(map[string]string{"hold": hold, "instance": what})}}}}
			return in.decide(d)
		}
	}
	var gen int64
	var h evidence.Health
	started := false // a generation that runs this revision was started
	if has {
		gen = view.Int(k.Instance, inst, "generation")
		h = in.health(inst.ID, gen)
		p, err := v.ObjectByID(view.ID(k.Instance, inst, "placement"))
		if err != nil {
			return err
		}
		started = derive.Runs(view.Named(k.Placement, p), view.Named(k.Workload, w))
		if st := view.Str(k.Instance, inst, "state"); st == "done" && started && !held {
			// A job converges when its process exits 0 (release 7): it is done.
			var end map[string]string
			view.JSON(k.Instance, inst, "last_end", &end)
			ev := map[string]string{"finished": "exit " + end["code"], "node": end["node"], "session": end["session"],
				"done_generation": strconv.FormatInt(gen, 10)}
			d := admission.Decision{Tenant: w.Tenant, RequestID: ident.New(), Target: wid,
				Reason: fmt.Sprintf("%s: the job finished at generation %d on %s (exit %s)", w.Name, gen, end["node"], end["code"]),
				Rows: []admission.DecisionRow{{Op: "update", Kind: "outcome", ID: out.ID, Prev: out.Rev, Fields: map[string]json.RawMessage{
					"state": raw("converged"), "evidence": raw(ev)}}}}
			return in.decide(d)
		}
		runs := view.Str(k.Instance, inst, "state") == "placed" && started && !held
		readyFor := time.Duration(h.Exec.ReadyForMs) * time.Millisecond
		if runs && h.State == evidence.Ready && readyFor < c.o.Timing.Settle {
			// A due time computed from the report: convergence is due once it has stayed ready
			// for the settle time. The progress deadline below may come first.
			in.waitReport(c.o.Timing.Settle-readyFor, "outcome", "state",
				fmt.Sprintf("%s: converges once generation %d has been ready for %s", w.Name, gen, secs(c.o.Timing.Settle)))
		}
		if runs && h.State == evidence.Ready && readyFor >= c.o.Timing.Settle {
			ev := map[string]string{"node": h.Node, "session": h.Session.String(), "seq": strconv.FormatUint(h.Seq, 10),
				"generation": strconv.FormatInt(gen, 10), "ready_for_ms": strconv.FormatInt(h.Exec.ReadyForMs, 10)}
			d := admission.Decision{Tenant: w.Tenant, RequestID: ident.New(), Target: wid,
				Reason: fmt.Sprintf("%s: ready for %s at generation %d on %s (session %s, report %d)", w.Name,
					secs(time.Duration(h.Exec.ReadyForMs)*time.Millisecond), gen, h.Node, h.Session, h.Seq),
				Rows: []admission.DecisionRow{{Op: "update", Kind: "outcome", ID: out.ID, Prev: out.Rev, Fields: map[string]json.RawMessage{
					"state": raw("converged"), "evidence": raw(ev)}}}}
			return in.decide(d)
		}
	}
	// The progress deadline (assumed choice 8), in the cluster's running time: the later of
	// the running time of the entry that made the outcome (its changeset's) plus
	// ProgressDeadline, and the last resume or start plus Grace (rule 3 of the long pause).
	made, err := v.RunningAt(out.Index)
	if err != nil {
		return err
	}
	deadline := time.Duration(made)*time.Millisecond + c.o.Timing.ProgressDeadline
	if g := time.Duration(in.lastResume()) + c.o.Timing.Grace(); g > deadline {
		deadline = g
	}
	if deadline > time.Duration(in.running()) {
		in.waitUntil(deadline+10*time.Millisecond, "outcome", "", "entry",
			fmt.Sprintf("%s: rev %s fails if not converged within %s", w.Name, view.Str(k.Outcome, out, "target_rev"), secs(c.o.Timing.ProgressDeadline)))
		return nil
	}
	reason := "not converged within " + secs(c.o.Timing.ProgressDeadline)
	ev := map[string]string{}
	// An open diagnosis is copied only when it is about this outcome's revision. One that
	// names another revision judged a generation that did not run this one.
	if dg, ok, err := view.OpenDiagnosis(v, k, wid); err != nil {
		return err
	} else if ok && view.Str(k.Diagnosis, dg, "target_rev") == view.Str(k.Outcome, out, "target_rev") {
		code := view.Str(k.Diagnosis, dg, "code")
		reason += "; error[" + code + "]"
		ev["diagnosis"], ev["code"] = dg.ID.String(), code
		b, _ := json.Marshal(view.Facts(k, dg))
		ev["facts"] = string(b)
	} else if has && !started {
		// Only what the store shows. Why none was started is explain's and the view's to
		// tell, from the instances controller's evaluation and this run's memory.
		m := fmt.Sprintf("no generation of revision %s was started: generation %d runs an earlier revision",
			view.Str(k.Outcome, out, "target_rev"), gen)
		reason += "; " + m
		ev["missing"] = m
	} else {
		m := missing(has, view.Str(k.Instance, inst, "state"), gen, h)
		if held {
			m = fmt.Sprintf("the workload is held, and node %s has not reported the stop of generation %d", view.Str(k.Instance, inst, "node"), gen)
		}
		reason += "; " + m
		ev["missing"] = m
	}
	d := admission.Decision{Tenant: w.Tenant, RequestID: ident.New(), Target: wid,
		Reason: fmt.Sprintf("%s: rev %s %s", w.Name, view.Str(k.Outcome, out, "target_rev"), reason),
		Rows: []admission.DecisionRow{{Op: "update", Kind: "outcome", ID: out.ID, Prev: out.Rev, Fields: map[string]json.RawMessage{
			"state": raw("failed"), "reason": raw(reason), "evidence": raw(ev)}}}}
	return in.decide(d)
}

// missing says what evidence a failed outcome lacked, when no diagnosis was open.
func missing(has bool, state string, gen int64, h evidence.Health) string {
	switch {
	case !has:
		return "no instance placed: waiting for a node with a session"
	case state == "backoff":
		return fmt.Sprintf("generation %d ended; waiting to restart", gen)
	case state == "waiting":
		return fmt.Sprintf("generation %d lost its node; waiting for a node with a session", gen)
	case h.Node == "":
		return fmt.Sprintf("no counted report about generation %d", gen)
	case h.State == evidence.Unknown:
		return fmt.Sprintf("no counted report since session %s seq %d", h.Session, h.Seq)
	case h.State == evidence.Ready:
		return fmt.Sprintf("ready for %s at generation %d, less than the settle time", secs(time.Duration(h.Exec.ReadyForMs)*time.Millisecond), gen)
	}
	return fmt.Sprintf("generation %d not ready (session %s seq %d)", gen, h.Session, h.Seq)
}

// failDelete fails a retiring object's delete once the progress deadline passes, copying what
// still holds the object (plans/controllers.md, slice 1, decision 4). The retirement is not
// given up: the object retires when nothing holds it, and the outcome stays failed.
func (c *Controllers) failDelete(in *invocation, w store.Object) error {
	v := store.View(in.v)
	outs, err := c.progressing(v, w)
	if err != nil {
		return err
	}
	if len(outs) == 0 {
		return in.nothing("%s is retiring, and no outcome of its changesets is still progressing", w.Name)
	}
	out := outs[len(outs)-1] // the delete's: the newest
	made, err := v.RunningAt(out.Index)
	if err != nil {
		return err
	}
	deadline := time.Duration(made)*time.Millisecond + c.o.Timing.ProgressDeadline
	if g := time.Duration(in.lastResume()) + c.o.Timing.Grace(); g > deadline {
		deadline = g
	}
	if deadline > time.Duration(in.running()) {
		in.waitUntil(deadline+10*time.Millisecond, "outcome", "", "entry",
			fmt.Sprintf("%s: its delete fails if it is not retired within %s", w.Name, secs(c.o.Timing.ProgressDeadline)))
		return nil
	}
	hs, err := admission.Holds(v, w.ID)
	if err != nil {
		return err
	}
	if len(hs) == 0 {
		// Nothing holds it: its tombstone is next, and converges this.
		return in.nothing("nothing holds %s: its tombstone is next, and that converges its delete's outcome", w.Name)
	}
	held := strings.Join(admission.HoldLines(hs, 4), "; ")
	if len(held) > 700 {
		held = held[:700] + "..."
	}
	reason := "not retired within " + secs(c.o.Timing.ProgressDeadline) + "; held by " + held
	d := admission.Decision{Tenant: w.Tenant, RequestID: ident.New(), Target: w.ID,
		Reason: fmt.Sprintf("%s: rev %s %s", w.Name, view.Str(c.k.Outcome, out, "target_rev"), reason),
		Rows: []admission.DecisionRow{{Op: "update", Kind: "outcome", ID: out.ID, Prev: out.Rev, Fields: map[string]json.RawMessage{
			"state": raw("failed"), "reason": raw(reason), "evidence": raw(map[string]string{"held_by": held})}}}}
	return in.decide(d)
}

// progressing lists the progressing outcomes of an object's revisions, oldest first.
func (c *Controllers) progressing(v store.View, w store.Object) ([]store.Object, error) {
	hist, err := v.History(w.ID)
	if err != nil {
		return nil, err
	}
	seen := map[ident.ID]bool{}
	var out []store.Object
	for _, h := range hist {
		if h.Changeset.IsZero() || seen[h.Changeset] {
			continue
		}
		seen[h.Changeset] = true
		outs, err := v.Outcomes(h.Changeset)
		if err != nil {
			return nil, err
		}
		for _, o := range outs {
			if view.ID(c.k.Outcome, o, "target") == w.ID && view.Str(c.k.Outcome, o, "state") == "progressing" {
				out = append(out, o)
			}
		}
	}
	return out, nil
}

// convergeDelete converges the progressing outcomes of a retired object's revisions: the
// delete's, once its tombstone is written. The history, the outcomes and the decisions all
// come through the invocation's one view: a worker never holds two reads at once
// (store/readcheck.go). The start-up read invokes this for the target of every outcome still
// progressing, so a delete whose tombstone was written just before the control plane stopped
// converges after the next start.
func (c *Controllers) convergeDelete(in *invocation, w store.Object) error {
	outs, err := c.progressing(in.v, w)
	if err != nil {
		return err
	}
	if len(outs) == 0 {
		return in.nothing("%s is retired, and no outcome of its changesets is still progressing", w.Name)
	}
	var ds []admission.Decision
	for _, o := range outs {
		ds = append(ds, admission.Decision{Tenant: w.Tenant, RequestID: ident.New(), Target: w.ID,
			Reason: fmt.Sprintf("%s: retired; the tombstone is written", w.Name),
			Rows: []admission.DecisionRow{{Op: "update", Kind: "outcome", ID: o.ID, Prev: o.Rev, Fields: map[string]json.RawMessage{
				"state": raw("converged")}}}})
	}
	for _, d := range ds {
		if err := in.decide(d); err != nil {
			return err
		}
	}
	return nil
}

// holdField is, per decision kind that can hold its object, the field whose change ends the
// hold (admission's holds table), as controller:retirement's declaration lists it.
var holdField = map[string]string{"instance": "state", "volume_node": "state", "diagnosis": "state", "certificate": "chain", "dns_record": "status"}

// reconcileRetirement is controller:retirement, for a retiring object of any declared kind:
// once nothing holds it, it writes the tombstone (plans/controllers.md, slice 1). What holds an
// object is read from the store alone (admission.Holds): the references of the dependency
// obligation that resolve to it, and the decisions that belong to it. Admission checks the
// same in commit order (D0107), and the applier checks the references again (verdict held).
func (c *Controllers) reconcileRetirement(in *invocation) error {
	v, o, id := store.View(in.v), in.o, in.obj
	if o.State != store.Retiring {
		return in.nothing("%s is %s: this controller acts on an object only while it retires", o.Name, o.State)
	}
	hs, err := admission.Holds(v, id)
	if err != nil {
		return err
	}
	for _, h := range hs {
		// What holds the object is what the retirement waits on: a referrer that has not
		// retired, or a decision that belongs to the object and still holds something.
		switch {
		case h.Through != "":
			in.waitRead(kinds.AnyKind, kinds.FieldState, "on %s: %s retires once that %s is retired, or no longer refers to it", h, o.Name, h.Kind)
		default:
			in.waitRead(h.Kind, holdField[h.Kind], "on %s", h)
		}
	}
	if len(hs) > 0 {
		return nil
	}
	kr, err := v.KindRev(o.KindRev)
	if err != nil {
		return err
	}
	d := admission.Decision{Tenant: o.Tenant, RequestID: ident.New(), Target: id,
		Reason: fmt.Sprintf("%s %s: nothing holds it any more; its retirement completes", kr.Name, o.Name),
		Rows:   []admission.DecisionRow{{Op: "tombstone", Kind: kr.Name, ID: id, Name: o.Name, Prev: o.Rev}}}
	return in.decide(d)
}
