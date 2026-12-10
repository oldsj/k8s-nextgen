package controllers

import (
	"encoding/json"
	"fmt"
	"slices"
	"strconv"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/diag"
	"github.com/oldsj/k8s-nextgen/internal/evidence"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/runclock"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// candidate is what the evidence says about a workload's instance now: a code with its facts,
// ready, or nothing to judge.
type candidate struct {
	code  string
	facts map[string]string
	ready bool
}

// reconcileDiagnosis is controller:diagnoses for one workload (plans/stage2.md, "Opening and
// ending"). One diagnosis is open per workload, keyed by code and revision:
//   - it opens on a counted report that shows its condition: fresh for R0105 and R0107, any
//     counted event for the rest;
//   - a different code, or the same code at a new revision, replaces it in one decision, if the
//     bucket holds two; otherwise the replacement waits and the view says it is damped;
//   - the same code with different facts writes nothing;
//   - it ends `ready` on a fresh counted report showing the instance ready, if the bucket holds
//     two; otherwise the end waits and the view says it is damped;
//   - it ends `retired` when retirement starts, whatever the bucket.
func (c *Controllers) reconcileDiagnosis(in *invocation) error {
	v, w, wid := store.View(in.v), in.o, in.obj
	if w.State == store.Retired {
		c.o.Buckets.Forget(wid)
		return nil
	}
	k := c.k
	open, hasOpen, err := view.OpenDiagnosis(v, k, wid)
	if err != nil {
		return err
	}
	now := runclock.At(c.running()) // the damping window is in the cluster's running time
	if err := c.loadBucket(v, w, now); err != nil {
		return err
	}
	end := func(reason string) admission.DecisionRow {
		return admission.DecisionRow{Op: "update", Kind: "diagnosis", ID: open.ID, Prev: open.Rev, Fields: map[string]json.RawMessage{
			"state": raw("ended"), "end_reason": raw(reason)}}
	}
	d := admission.Decision{Tenant: w.Tenant, RequestID: ident.New(), Target: wid}
	if w.State == store.Retiring {
		if !hasOpen {
			return nil
		}
		d.Reason = fmt.Sprintf("%s: retiring; %s ends", w.Name, view.Str(k.Diagnosis, open, "code"))
		d.Rows = []admission.DecisionRow{end("retired")}
		if err := in.decide(d); err != nil {
			return err
		}
		c.o.Buckets.Spend(wid, 1, now)
		return nil
	}
	inst, has, err := view.InstanceOf(v, k, wid)
	if err != nil || !has {
		return err
	}
	cand := c.candidate(in, w, inst)
	switch {
	case cand.ready:
		if !hasOpen {
			c.o.Buckets.ClearDamped(wid)
			return nil
		}
		ok, wait := c.o.Buckets.CanEnd(wid, now)
		if !ok {
			c.o.Buckets.SetDamped(wid, wait, now)
			in.waitUntil(time.Duration(c.running())+wait+10*time.Millisecond, "diagnosis", "", "entry",
				fmt.Sprintf("%s: its diagnosis ends once the damping bucket holds two", w.Name))
			return nil
		}
		code := view.Str(k.Diagnosis, open, "code")
		d.Reason = fmt.Sprintf("%s: ready; %s ends", w.Name, code)
		d.Rows = []admission.DecisionRow{end("ready")}
		if err := in.decide(d); err != nil {
			return err
		}
		c.o.Buckets.Spend(wid, 1, now)
		return nil
	case cand.code == "":
		return nil
	}
	if hasOpen && view.Str(k.Diagnosis, open, "code") == cand.code && view.Str(k.Diagnosis, open, "target_rev") == w.Rev.String() {
		c.o.Buckets.ClearDamped(wid)
		return nil // the same code: the view shows the live facts
	}
	if hasOpen {
		// A replacement draws on the same bucket as an end, so a code that alternates is held to
		// the bound. Until it refills, the stored diagnosis is stale and the view says so.
		if ok, wait := c.o.Buckets.CanEnd(wid, now); !ok {
			line := ""
			if decl, ok := k.Workload.Diagnosis(cand.code); ok {
				line = diag.Render(decl, cand.facts).Line()
			}
			c.o.Buckets.SetDampedReplace(wid, cand.code, line, wait, now)
			in.waitUntil(time.Duration(c.running())+wait+10*time.Millisecond, "diagnosis", "", "entry",
				fmt.Sprintf("%s: %s replaces its diagnosis once the damping bucket holds two", w.Name, cand.code))
			return nil
		}
	}
	c.o.Buckets.ClearDamped(wid)
	newID := ident.New()
	gen := view.Int(k.Instance, inst, "generation")
	ins := admission.DecisionRow{Op: "insert", Kind: "diagnosis", ID: newID, Name: inst.Name, Fields: map[string]json.RawMessage{
		"target": raw(wid.String()), "target_rev": raw(w.Rev.String()), "instance": raw(inst.ID.String()),
		"generation": raw(gen), "code": raw(cand.code), "state": raw("open"), "facts": raw(cand.facts)}}
	line := ""
	if decl, ok := k.Workload.Diagnosis(cand.code); ok {
		line = diag.Render(decl, cand.facts).Line()
	}
	cost := 1
	if hasOpen {
		e := end("replaced")
		e.Fields["replaced_by"] = raw(newID.String())
		d.Rows = []admission.DecisionRow{e, ins}
		d.Reason = fmt.Sprintf("%s: %s replaces %s: %s", w.Name, cand.code, view.Str(k.Diagnosis, open, "code"), line)
		cost = 2
	} else {
		d.Rows = []admission.DecisionRow{ins}
		d.Reason = fmt.Sprintf("%s: opens %s", w.Name, line)
	}
	if err := in.decide(d); err != nil {
		return err
	}
	c.o.Buckets.Spend(wid, cost, now)
	return nil
}

// loadBucket rebuilds a workload's bucket after a start, and refills it on a new revision.
func (c *Controllers) loadBucket(v store.View, w store.Object, now time.Time) error {
	b := c.o.Buckets
	if !b.Known(w.ID) {
		dc, err := c.o.Admit.ControllerID(v, admission.Diagnoses)
		if err != nil {
			return err
		}
		recs, err := v.Decisions(rev.Index{}, store.DecisionFilter{Target: w.ID, Kind: "diagnosis", Controller: dc}, 0)
		if err != nil {
			return err
		}
		var past []diag.Transition
		for _, r := range recs {
			at, err := v.RunningAt(r.Index)
			if err != nil {
				return err
			}
			past = append(past, diag.Transition{At: runclock.At(runclock.Running(time.Duration(at) * time.Millisecond)), Cost: len(r.Rows)})
		}
		b.Load(w.ID, w.Rev.String(), past, now)
	}
	b.Revision(w.ID, w.Rev.String(), now)
	return nil
}

// candidate reads the instance's current generation in the evidence.
func (c *Controllers) candidate(in *invocation, w, inst store.Object) candidate {
	k, v := c.k, store.View(in.v)
	gen := view.Int(k.Instance, inst, "generation")
	ms := func(n int64) string { return strconv.FormatInt(n, 10) }
	facts := map[string]string{"workload": w.Name}
	if end, ok := in.ended(inst.ID, gen); ok && !end.Lost {
		x := end.Exec
		p, _ := v.ObjectByID(view.ID(k.Instance, inst, "placement"))
		switch {
		case x.PullError != "":
			facts["image"], facts["error"] = view.Str(k.Placement, p, "image"), x.PullError
			return candidate{code: "R0101", facts: facts}
		case x.StartError != "":
			facts["error"] = x.StartError
			return candidate{code: "R0109", facts: facts}
		case !x.VolumeMissing.IsZero():
			facts["volume"], facts["node"], facts["error"] = x.VolumeMissing.String(), end.Node, x.VolumeError
			if vol, err := v.ObjectByID(x.VolumeMissing); err == nil {
				facts["volume"] = vol.Name
			}
			return candidate{code: "R0112", facts: facts}
		case x.Exit == nil:
			return candidate{} // stopped
		case x.Exit.OOMKilled:
			facts["memory"], facts["ran"] = ms(view.Int(k.Placement, p, "memory")), ms(x.Exit.RanMs)
			return candidate{code: "R0106", facts: facts}
		case view.Str(k.Placement, p, "lifecycle") == "job":
			if x.Exit.Code == 0 {
				return candidate{}
			}
			facts["code"], facts["ran"] = strconv.Itoa(x.Exit.Code), ms(x.Exit.RanMs)
			return candidate{code: "R0103", facts: facts}
		case x.EverReady:
			facts["code"], facts["ran"], facts["ready_for"] = strconv.Itoa(x.Exit.Code), ms(x.Exit.RanMs), ms(x.MaxReadyForMs)
			return candidate{code: "R0104", facts: facts}
		}
		facts["code"], facts["ran"] = strconv.Itoa(x.Exit.Code), ms(x.Exit.RanMs)
		return candidate{code: "R0102", facts: facts}
	}
	if view.Str(k.Instance, inst, "state") == "waiting" {
		// A pinned volume keeps the instance waiting for its node (R0111).
		pins, err := c.pins(v, w)
		if err != nil {
			return candidate{}
		}
		if node := pinnedNode(pins); node != "" && !slices.Contains(in.placeableFor(isolation(k, w)), node) {
			for _, p := range pins {
				if p.node == node {
					facts["volume"], facts["node"] = p.vol.Name, node
					return candidate{code: "R0111", facts: facts}
				}
			}
		}
		return candidate{}
	}
	if view.Str(k.Instance, inst, "state") != "placed" {
		return candidate{}
	}
	h := in.health(inst.ID, gen)
	// A child killed for memory while the main process runs: R0108, whatever the readiness,
	// until ChildOOM passes with no new kill.
	if x := h.Exec; h.State != evidence.Unknown && x.State == "running" && x.OOMKills > 0 {
		if left := c.o.Timing.ChildOOM - time.Duration(x.SinceOOMMs)*time.Millisecond; left > 0 {
			p, _ := v.ObjectByID(view.ID(k.Instance, inst, "placement"))
			facts["memory"], facts["kills"], facts["since"] = ms(view.Int(k.Placement, p, "memory")), ms(x.OOMKills), ms(x.SinceOOMMs)
			in.waitReport(left, "diagnosis", "code", fmt.Sprintf("%s: R0108 ends once no child has been killed for memory for %s", w.Name, secs(c.o.Timing.ChildOOM)))
			return candidate{code: "R0108", facts: facts}
		}
	}
	switch {
	case h.State == evidence.Ready:
		return candidate{ready: true}
	case h.State != evidence.NotReady || h.Exec.State != "running":
		return candidate{}
	}
	within := view.FInt(k.Workload, w, kinds.WorkloadReadyWithin)
	if h.Exec.UpMs < within {
		// A due time computed from the report: not ready is a diagnosis once ready_within passes.
		in.waitReport(time.Duration(within-h.Exec.UpMs)*time.Millisecond, "workload", "ready_within",
			fmt.Sprintf("%s: not ready is diagnosed once it has run for %d ms", w.Name, within))
		return candidate{}
	}
	facts["ran"] = ms(h.Exec.UpMs)
	var calls []string
	view.FJSON(k.Workload, w, kinds.WorkloadCalls, &calls)
	for _, name := range calls {
		callee, err := v.Object(w.Tenant, k.Workload.Kind, name)
		if err != nil {
			continue
		}
		notReady, code := c.calleeNotReady(in, callee)
		if notReady {
			facts["callee"], facts["callee_id"] = name, callee.ID.String()
			if code != "" {
				facts["callee_code"] = code
			}
			return candidate{code: "R0107", facts: facts}
		}
	}
	facts["ready_within"] = ms(within) // R0110 and R0105 both say it
	if v4 := evidence.IPv4Only(h.Exec); len(v4) > 0 {
		facts["port"] = strconv.Itoa(v4[0])
		return candidate{code: "R0110", facts: facts}
	}
	ports := []string{}
	for _, p := range evidence.NotAccepting(h.Exec) {
		ports = append(ports, strconv.Itoa(p))
	}
	if len(ports) == 0 {
		// No report names a port: every declared port is not known to accept.
		for _, p := range view.FPorts(k.Workload, w, kinds.WorkloadPorts) {
			ports = append(ports, strconv.Itoa(p.Port))
		}
	}
	b, _ := json.Marshal(ports)
	facts["ports"] = string(b)
	if len(h.Exec.Listening) > 0 {
		var l []string
		for _, p := range h.Exec.Listening {
			l = append(l, strconv.Itoa(p))
		}
		b, _ := json.Marshal(l)
		facts["listening"] = string(b)
	}
	return candidate{code: "R0105", facts: facts}
}

// calleeNotReady: a callee is not ready when it has an open diagnosis, or a fresh report
// shows it not ready. A callee whose evidence is unknown is not yet known to be not ready.
func (c *Controllers) calleeNotReady(in *invocation, callee store.Object) (bool, string) {
	v := store.View(in.v)
	if o, ok, err := view.OpenDiagnosis(v, c.k, callee.ID); err == nil && ok {
		return true, view.Str(c.k.Diagnosis, o, "code")
	}
	inst, has, err := view.InstanceOf(v, c.k, callee.ID)
	if err != nil || !has {
		return false, ""
	}
	h := in.health(inst.ID, view.Int(c.k.Instance, inst, "generation"))
	return h.State == evidence.NotReady, ""
}
