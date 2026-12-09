package controllers

import (
	"context"
	"encoding/json"
	"fmt"
	"strconv"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/evidence"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

var (
	outcomesP   = authz.Principal{Controller: admission.Outcomes}
	retirementP = authz.Principal{Controller: admission.Retirement}
)

// reconcileOutcome is controller:outcomes for one workload:
//   - the current revision's progressing outcome converges on one counted, fresh report showing
//     the instance ready for the settle time, at a generation that runs that revision;
//   - a retired workload's delete outcome converges once the tombstone is written.
//   - a progressing outcome not converged by the progress deadline fails, copying the open
//     diagnosis (its identity, code and facts), or saying what evidence is missing.
//
// An outcome never changes once decided: only a progressing one is written.
func (c *Controllers) reconcileOutcome(ctx context.Context, wid ident.ID) error {
	v, w, gone, err := c.read(ctx, wid)
	if gone || err != nil {
		if gone {
			c.forget(wid)
		}
		return err
	}
	if w.State == store.Retired {
		// The workload's history is a read of its own, so this view is closed first: a worker
		// never holds two reads at once (see convergeDelete).
		v.Close()
		if err := c.convergeDelete(ctx, w); err != nil {
			return err
		}
		c.forget(wid)
		return nil
	}
	defer v.Close()
	k := c.k
	if w.State != store.Live {
		return nil
	}
	out, ok, err := view.CurrentOutcome(v, k, w)
	if err != nil || !ok || view.Str(k.Outcome, out, "state") != "progressing" {
		return err
	}
	inst, has, err := view.InstanceOf(v, k, wid)
	if err != nil {
		return err
	}
	var gen int64
	var h evidence.Health
	if has {
		gen = view.Int(k.Instance, inst, "generation")
		h = c.o.Evidence.Health(inst.ID, gen)
		p, err := v.ObjectByID(view.ID(k.Instance, inst, "placement"))
		if err != nil {
			return err
		}
		if view.Str(k.Instance, inst, "state") == "placed" && derive.Runs(view.Named(k.Placement, p), view.Named(k.Workload, w)) &&
			h.State == evidence.Ready && time.Duration(h.Exec.ReadyForMs)*time.Millisecond >= c.o.Timing.Settle {
			ev := map[string]string{"node": h.Node, "session": h.Session.String(), "seq": strconv.FormatUint(h.Seq, 10),
				"generation": strconv.FormatInt(gen, 10), "ready_for_ms": strconv.FormatInt(h.Exec.ReadyForMs, 10)}
			d := admission.Decision{Tenant: w.Tenant, RequestID: ident.New(), Target: wid,
				Reason: fmt.Sprintf("%s: ready for %s at generation %d on %s (session %s, report %d)", w.Name,
					secs(time.Duration(h.Exec.ReadyForMs)*time.Millisecond), gen, h.Node, h.Session, h.Seq),
				Rows: []admission.DecisionRow{{Op: "update", Kind: "outcome", ID: out.ID, Prev: out.Rev, Fields: map[string]json.RawMessage{
					"state": raw("converged"), "evidence": raw(ev)}}}}
			return c.decide(ctx, v, outcomesP, d)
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
	if g := time.Duration(c.lastResume()) + c.o.Timing.Grace(); g > deadline {
		deadline = g
	}
	if wait := deadline - time.Duration(c.running()); wait > 0 {
		c.outcomes.AddAfter(wid, wait+10*time.Millisecond)
		return nil
	}
	reason := "not converged within " + secs(c.o.Timing.ProgressDeadline)
	ev := map[string]string{}
	if dg, ok, err := view.OpenDiagnosis(v, k, wid); err != nil {
		return err
	} else if ok {
		code := view.Str(k.Diagnosis, dg, "code")
		reason += "; error[" + code + "]"
		ev["diagnosis"], ev["code"] = dg.ID.String(), code
		b, _ := json.Marshal(view.Facts(k, dg))
		ev["facts"] = string(b)
	} else {
		m := missing(has, view.Str(k.Instance, inst, "state"), gen, h)
		reason += "; " + m
		ev["missing"] = m
	}
	d := admission.Decision{Tenant: w.Tenant, RequestID: ident.New(), Target: wid,
		Reason: fmt.Sprintf("%s: rev %s %s", w.Name, view.Str(k.Outcome, out, "target_rev"), reason),
		Rows: []admission.DecisionRow{{Op: "update", Kind: "outcome", ID: out.ID, Prev: out.Rev, Fields: map[string]json.RawMessage{
			"state": raw("failed"), "reason": raw(reason), "evidence": raw(ev)}}}}
	return c.decide(ctx, v, outcomesP, d)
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

// convergeDelete converges the progressing outcomes of a retired workload's revisions: the
// delete's, once its tombstone is written.
//
// It holds one read at a time: the history first, which the store reads and closes, and only
// then a view for the outcomes and the decisions. The store has four reader connections and
// this controller four workers. When each worker held a view and then asked for the history,
// the four views were every connection and each worker waited for a fifth: every read of the
// store stopped until the views' 60 s budget ended, and then again for the next four retired
// workloads. The caller therefore holds no view when it calls this.
func (c *Controllers) convergeDelete(ctx context.Context, w store.Object) error {
	hist, err := c.o.Store.History(ctx, w.ID, c.o.Budget)
	if err != nil {
		return err
	}
	v, w, gone, err := c.read(ctx, w.ID)
	if gone || err != nil {
		return err
	}
	defer v.Close()
	if w.State != store.Retired {
		return nil
	}
	seen := map[ident.ID]bool{}
	var ds []admission.Decision
	for _, h := range hist {
		if h.Changeset.IsZero() || seen[h.Changeset] {
			continue
		}
		seen[h.Changeset] = true
		outs, err := v.Outcomes(h.Changeset)
		if err != nil {
			return err
		}
		for _, o := range outs {
			if view.ID(c.k.Outcome, o, "target") != w.ID || view.Str(c.k.Outcome, o, "state") != "progressing" {
				continue
			}
			ds = append(ds, admission.Decision{Tenant: w.Tenant, RequestID: ident.New(), Target: w.ID,
				Reason: fmt.Sprintf("%s: retired; the tombstone is written", w.Name),
				Rows: []admission.DecisionRow{{Op: "update", Kind: "outcome", ID: o.ID, Prev: o.Rev, Fields: map[string]json.RawMessage{
					"state": raw("converged")}}}})
		}
	}
	for _, d := range ds {
		if err := c.decide(ctx, v, outcomesP, d); err != nil {
			return err
		}
	}
	return nil
}

// reconcileRetirement is controller:retirement: once every instance of a retiring workload is
// stopped or done, it writes the tombstone.
func (c *Controllers) reconcileRetirement(ctx context.Context, wid ident.ID) error {
	v, w, gone, err := c.read(ctx, wid)
	if gone || err != nil {
		return err
	}
	defer v.Close()
	if w.State != store.Retiring {
		return nil
	}
	insts, err := v.Belonging(wid, c.k.Instance.Kind)
	if err != nil {
		return err
	}
	for _, in := range insts {
		switch view.Str(c.k.Instance, in, "state") {
		case "stopped", "done":
		default:
			return nil
		}
	}
	d := admission.Decision{Tenant: w.Tenant, RequestID: ident.New(), Target: wid,
		Reason: fmt.Sprintf("%s: every instance stopped (%d)", w.Name, len(insts)),
		Rows:   []admission.DecisionRow{{Op: "tombstone", Kind: "workload", ID: wid, Name: w.Name, Prev: w.Rev}}}
	return c.decide(ctx, v, retirementP, d)
}
