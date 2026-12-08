package controllers

import (
	"context"
	"encoding/json"
	"fmt"
	"strconv"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/evidence"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

var (
	outcomesP   = authz.Principal{Controller: admission.Outcomes}
	retirementP = authz.Principal{Controller: admission.Retirement}
)

// copiedFacts are the workload fields a placement copies; a placement runs a revision whose
// values for these equal its own.
var copiedFacts = []string{"image", "command", "port", "isolation", "lifecycle", "memory", "env"}

// reconcileOutcome is controller:outcomes for one workload:
//   - the current revision's progressing outcome converges on one counted, fresh report showing
//     the instance ready for the settle time, at a generation that runs that revision;
//   - a retired workload's delete outcome converges once the tombstone is written.
//
// Failing an outcome at the progress deadline comes with diagnoses in slice 6.
func (c *Controllers) reconcileOutcome(ctx context.Context, wid ident.ID) error {
	v, w, gone, err := c.read(ctx, wid)
	if gone || err != nil {
		if gone {
			c.forget(wid)
		}
		return err
	}
	defer v.Close()
	k := c.k
	if w.State == store.Retired {
		if err := c.convergeDelete(ctx, v, w); err != nil {
			return err
		}
		c.forget(wid)
		return nil
	}
	if w.State != store.Live {
		return nil
	}
	out, ok, err := view.CurrentOutcome(v, k, w)
	if err != nil || !ok || view.Str(k.Outcome, out, "state") != "progressing" {
		return err
	}
	inst, has, err := view.InstanceOf(v, k, wid)
	if err != nil || !has || view.Str(k.Instance, inst, "state") != "placed" {
		return err
	}
	gen := view.Int(k.Instance, inst, "generation")
	p, err := v.ObjectByID(view.ID(k.Instance, inst, "placement"))
	if err != nil {
		return err
	}
	if !runs(k, p, w) {
		return nil
	}
	h := c.o.Evidence.Health(inst.ID, gen)
	if h.State != evidence.Ready || time.Duration(h.Exec.ReadyForMs)*time.Millisecond < c.o.Timing.Settle {
		return nil
	}
	ev := map[string]string{"node": h.Node, "session": h.Session.String(), "seq": strconv.FormatUint(h.Seq, 10),
		"generation": strconv.FormatInt(gen, 10), "ready_for_ms": strconv.FormatInt(h.Exec.ReadyForMs, 10)}
	d := admission.Decision{Tenant: w.Tenant, RequestID: ident.New(), Target: wid,
		Reason: fmt.Sprintf("%s: ready for %s at generation %d on %s (session %s, report %d)", w.Name,
			secs(time.Duration(h.Exec.ReadyForMs)*time.Millisecond), gen, h.Node, h.Session, h.Seq),
		Rows: []admission.DecisionRow{{Op: "update", Kind: "outcome", ID: out.ID, Prev: out.Rev, Fields: map[string]json.RawMessage{
			"state": raw("converged"), "evidence": raw(ev)}}}}
	return c.decide(ctx, outcomesP, d)
}

// runs says whether a placement runs the workload's current revision: its copied facts equal
// the workload's.
func runs(k view.Kinds, p, w store.Object) bool {
	for _, name := range copiedFacts {
		pf, ok1 := k.Placement.FieldByName(name)
		wf, ok2 := k.Workload.FieldByName(name)
		if !ok1 || !ok2 {
			continue
		}
		a, b := p.Fields[pf.ID], w.Fields[wf.ID]
		if norm(a) == norm(b) {
			continue
		}
		return false
	}
	return true
}

// norm treats a missing value as absent, for comparing.
func norm(v kinds.Value) string {
	b, _ := json.Marshal(v)
	return string(b)
}

// convergeDelete converges the progressing outcomes of a retired workload's revisions: the
// delete's, once its tombstone is written.
func (c *Controllers) convergeDelete(ctx context.Context, v store.View, w store.Object) error {
	hist, err := c.o.Store.History(ctx, w.ID, c.o.Budget)
	if err != nil {
		return err
	}
	seen := map[ident.ID]bool{}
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
			d := admission.Decision{Tenant: w.Tenant, RequestID: ident.New(), Target: w.ID,
				Reason: fmt.Sprintf("%s: retired; the tombstone is written", w.Name),
				Rows: []admission.DecisionRow{{Op: "update", Kind: "outcome", ID: o.ID, Prev: o.Rev, Fields: map[string]json.RawMessage{
					"state": raw("converged")}}}}
			if err := c.decide(ctx, outcomesP, d); err != nil {
				return err
			}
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
	return c.decide(ctx, retirementP, d)
}
