package controllers

import (
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/diag"
	"github.com/oldsj/k8s-nextgen/internal/evidence"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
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
	// unknown says why no report judges the instance now: none counted in this run, or the
	// last one stale. Empty when a counted fresh report does.
	unknown string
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
//   - it ends `retired` when retirement starts, whatever the bucket;
//   - while the workload is held, the candidate is R0113, whatever the reports say, and R0113
//     ends `lifted` when the hold is lifted, whatever the bucket (release 7);
//   - a job whose process exited 0 reads as ready: what was open ends.
func (c *Controllers) reconcileDiagnosis(in *invocation) error {
	v, w, wid := store.View(in.v), in.o, in.obj
	// The damping buckets: the workload's own, or a copy when the invocation is only
	// evaluated for explain.
	bk := in.buckets()
	if w.State == store.Retired {
		bk.Forget(wid)
		return in.nothing("%s is retired", w.Name)
	}
	k := c.k
	open, hasOpen, err := view.OpenDiagnosis(v, k, wid)
	if err != nil {
		return err
	}
	// One reading of the running clock for the whole function. The damping window is in the
	// cluster's running time, and a damped end's due time is this reading plus the bucket's
	// wait: with a second reading there, the due time moved by a millisecond from one
	// evaluation to the next.
	running := in.running()
	now := runclock.At(running)
	if err := c.loadBucket(bk, v, w, now); err != nil {
		return err
	}
	end := func(reason string) admission.DecisionRow {
		return admission.DecisionRow{Op: "update", Kind: "diagnosis", ID: open.ID, Prev: open.Rev, Fields: map[string]json.RawMessage{
			"state": raw("ended"), "end_reason": raw(reason)}}
	}
	d := admission.Decision{Tenant: w.Tenant, RequestID: ident.New(), Target: wid}
	if w.State == store.Retiring {
		if !hasOpen {
			return in.nothing("%s is retiring and has no open diagnosis", w.Name)
		}
		d.Reason = fmt.Sprintf("%s: retiring; %s ends", w.Name, view.Str(k.Diagnosis, open, "code"))
		d.Rows = []admission.DecisionRow{end("retired")}
		if err := in.decide(d); err != nil {
			return err
		}
		bk.Spend(wid, 1, now)
		return nil
	}
	inst, has, err := view.InstanceOf(v, k, wid)
	if err != nil {
		return err
	}
	// A held workload (release 7): R0113 says since when and by whom, whatever the reports
	// say. Once the hold is lifted it ends, whatever the bucket, as a retirement's does: it
	// is a person's change, not a reading of evidence that could flap.
	hold, held, err := view.HoldOf(v, k, w)
	if err != nil {
		return err
	}
	var cand candidate
	switch {
	case held:
		cand = candidate{code: "R0113", facts: map[string]string{"workload": w.Name, "since": hold.Since, "by": hold.By}}
	case hasOpen && view.Str(k.Diagnosis, open, "code") == "R0113":
		d.Reason = fmt.Sprintf("%s: the hold is lifted at rev %s; R0113 ends", w.Name, w.Rev)
		d.Rows = []admission.DecisionRow{end("lifted")}
		if err := in.decide(d); err != nil {
			return err
		}
		bk.Spend(wid, 1, now)
		return nil
	case !has:
		return in.nothing("%s has no instance, so no report is there to judge", w.Name)
	}
	// A report is about the generation the instance's placement started, and that generation
	// runs the facts the placement copied. While those are not the current revision's,
	// controller:instances owes a new generation, and no report judges the new revision: a
	// diagnosis stored now would name a revision that has not run (plans/controllers.md,
	// "After the independent check of slice 3", finding 5). A revision that changes only
	// fields taken live needs no new generation, and its reports are judged as before. A job
	// that is done runs again at a new generation (release 7).
	if st := view.Str(k.Instance, inst, "state"); !held && (st == "placed" || st == "backoff" || st == "done") {
		p, err := v.ObjectByID(view.ID(k.Instance, inst, "placement"))
		if err != nil && !errors.Is(err, store.ErrNotFound) {
			return err
		}
		if err == nil && !derive.Runs(view.Named(k.Placement, p), view.Named(k.Workload, w)) {
			// For explain: when the restart is held by the instances controller's decision
			// budget, the wait ends at the hold's end, and the line says so.
			held := ""
			if in.dry != nil {
				if until, ok := c.heldUntil(v, "instances", wid); ok {
					held = fmt.Sprintf(". That decision is held by controller:instances' decision budget until %d ms on the running clock, and is made then", until.Milliseconds())
				}
			}
			return in.waitRead("placement", "workload_rev", "for controller:instances to start a generation of %s that runs revision %s: generation %d was placed for revision %s, and a report about it does not judge revision %s%s",
				inst.Name, w.Rev, view.Int(k.Instance, inst, "generation"), view.Str(k.Placement, p, "workload_rev"), w.Rev, held)
		}
	}
	if !held {
		cand = c.candidate(in, w, inst, running)
	}
	// R0119 (plans/release-13.md, decisions 17 and 18), from the store alone: it stands in place
	// of R0102, R0104 or R0105 when a changeset removed a declared call after the start of the
	// workload's last ready generation, the call is still removed, and the workload it named
	// still exists. An open R0119 that no longer stands ends lifted, whatever the bucket, as
	// R0113's does: its call was declared again, or that workload is gone, which is a person's
	// change and does not flap. One whose removal a ready generation has followed since is
	// replaced or ends ready by the rules below.
	if !held {
		replaceable := cand.code == "R0102" || cand.code == "R0104" || cand.code == "R0105"
		r0119 := hasOpen && view.Str(k.Diagnosis, open, "code") == "R0119"
		if replaceable || (r0119 && !cand.ready) {
			rm, err := c.removedCall(in, w, inst)
			if err != nil {
				return err
			}
			switch {
			case replaceable && rm.stands:
				failing := cand.code
				if decl, ok := k.Workload.Diagnosis(cand.code); ok {
					failing += ": " + diag.Render(decl, cand.facts).First
				}
				cand = candidate{code: "R0119", facts: map[string]string{"workload": w.Name, "other": rm.other,
					"changeset": rm.changeset, "by": rm.by, "at": rm.at, "failing": failing}}
			case r0119 && rm.since && !rm.stands:
				d.Reason = fmt.Sprintf("%s: %s; R0119 ends", w.Name, rm.lifted)
				d.Rows = []admission.DecisionRow{end("lifted")}
				if err := in.decide(d); err != nil {
					return err
				}
				bk.Spend(wid, 1, now)
				return nil
			}
		}
	}
	// An open R0117 whose instance was placed on another node since it opened (a replace-now
	// workload, once another node could take it: plans/release-12.md, decision 14) ends lifted,
	// whatever the reports say, and its words name that node. The node the instance was on is
	// read from the instance as it was when the diagnosis opened.
	moved := ""
	if hasOpen && has && !held && view.Str(k.Diagnosis, open, "code") == "R0117" {
		if was, err := v.AsOf(open.Index, inst.ID); err == nil {
			if n := view.Str(k.Instance, inst, "node"); n != "" && view.Str(k.Instance, was, "node") != n {
				moved = n
			}
		}
	}
	switch {
	case hasOpen && view.Str(k.Diagnosis, open, "code") == "R0118" && (cand.ready || cand.code == ""):
		// R0118 ends lifted once the node's set no longer records the instance as lacking a
		// path (plans/release-12.md, decision 12), whatever the reports say. A session that
		// comes and goes can flap it, so the end draws on the bucket as a ready end does.
		ok, wait := bk.CanEnd(wid, now)
		if !ok {
			bk.SetDamped(wid, wait, now)
			in.waitUntil(time.Duration(running)+wait+10*time.Millisecond, "diagnosis", "", "entry",
				fmt.Sprintf("%s: its diagnosis ends once the damping bucket holds two", w.Name))
			return nil
		}
		// The open diagnosis's facts are not among the reads controller:diagnoses declares, so
		// the reason names no node.
		d.Reason = fmt.Sprintf("%s: its instance's node has a path to every node it needs, or needs none now; R0118 ends", w.Name)
		d.Rows = []admission.DecisionRow{end("lifted")}
		if err := in.decide(d); err != nil {
			return err
		}
		bk.Spend(wid, 1, now)
		return nil
	case moved != "":
		// A placement is a decision, not a reading that flaps, but the end still draws on the
		// bucket, as every end but a retirement's and a hold's does.
		ok, wait := bk.CanEnd(wid, now)
		if !ok {
			bk.SetDamped(wid, wait, now)
			in.waitUntil(time.Duration(running)+wait+10*time.Millisecond, "diagnosis", "", "entry",
				fmt.Sprintf("%s: its diagnosis ends once the damping bucket holds two", w.Name))
			return nil
		}
		d.Reason = fmt.Sprintf("%s: %s is placed again on node %s, as generation %d; R0117 ends", w.Name, inst.Name, moved, view.Int(k.Instance, inst, "generation"))
		d.Rows = []admission.DecisionRow{end("lifted")}
		if err := in.decide(d); err != nil {
			return err
		}
		bk.Spend(wid, 1, now)
		return nil
	case cand.ready:
		if !hasOpen {
			bk.ClearDamped(wid)
			return in.nothing("%s reports ready, and %s has no open diagnosis", inst.Name, w.Name)
		}
		// R0119 ends ready once a generation has stayed ready for the settle time an outcome
		// waits (plans/release-13.md, decision 18): a generation ready for less is not one the
		// rule counts as ready, and it would open again for the same removal if it failed now.
		if view.Str(k.Diagnosis, open, "code") == "R0119" {
			gen := view.Int(k.Instance, inst, "generation")
			h := in.health(inst.ID, gen)
			if readyFor := time.Duration(h.Exec.ReadyForMs) * time.Millisecond; h.State == evidence.Ready && readyFor < c.o.Timing.Settle {
				in.waitReport(c.o.Timing.Settle-readyFor, "diagnosis", "state",
					fmt.Sprintf("%s: R0119 ends once generation %d has been ready for %s", w.Name, gen, secs(c.o.Timing.Settle)))
				return in.nothing("%s is ready at generation %d, for %s of the settle time, %s: R0119 stays open until then", inst.Name, gen,
					secs(readyFor), secs(c.o.Timing.Settle))
			}
		}
		ok, wait := bk.CanEnd(wid, now)
		if !ok {
			bk.SetDamped(wid, wait, now)
			in.waitUntil(time.Duration(running)+wait+10*time.Millisecond, "diagnosis", "", "entry",
				fmt.Sprintf("%s: its diagnosis ends once the damping bucket holds two", w.Name))
			return nil
		}
		code := view.Str(k.Diagnosis, open, "code")
		d.Reason = fmt.Sprintf("%s: ready; %s ends", w.Name, code)
		d.Rows = []admission.DecisionRow{end("ready")}
		if err := in.decide(d); err != nil {
			return err
		}
		bk.Spend(wid, 1, now)
		return nil
	case cand.code == "":
		what := fmt.Sprintf("the reports about %s show neither ready nor a failure to diagnose now", inst.Name)
		if cand.unknown != "" {
			what = cand.unknown
		}
		// R0117 says the node is silent. Once the node has a connection open again that is no
		// longer so, and it ends even while no report yet shows the instance ready or failing:
		// end reason lifted, the silence lifted, since the seed has no other word for it. The
		// node's return is evidence that can flap, so the end draws on the bucket as a ready end
		// does.
		if node := view.Str(k.Instance, inst, "node"); hasOpen && view.Str(k.Diagnosis, open, "code") == "R0117" && !in.silent(node).silent {
			ok, wait := bk.CanEnd(wid, now)
			if !ok {
				bk.SetDamped(wid, wait, now)
				in.waitUntil(time.Duration(running)+wait+10*time.Millisecond, "diagnosis", "", "entry",
					fmt.Sprintf("%s: its diagnosis ends once the damping bucket holds two", w.Name))
				return nil
			}
			d.Reason = fmt.Sprintf("%s: node %s has a connection open again; R0117 ends (%s)", w.Name, node, what)
			d.Rows = []admission.DecisionRow{end("lifted")}
			if err := in.decide(d); err != nil {
				return err
			}
			bk.Spend(wid, 1, now)
			return nil
		}
		if hasOpen {
			return in.nothing("%s, so %s stays open", what, view.Str(k.Diagnosis, open, "code"))
		}
		return in.nothing("%s, so nothing is diagnosed", what)
	}
	if hasOpen && view.Str(k.Diagnosis, open, "code") == cand.code && view.Str(k.Diagnosis, open, "target_rev") == w.Rev.String() {
		bk.ClearDamped(wid)
		// The same code: the view shows the live facts.
		if held {
			return in.nothing("R0113 is open for revision %s: %s is held (%s)", w.Rev, w.Name, hold.Line())
		}
		return in.nothing("%s is open for revision %s, and the reports about %s still show it", cand.code, w.Rev, inst.Name)
	}
	if hasOpen {
		// A replacement draws on the same bucket as an end, so a code that alternates is held to
		// the bound. Until it refills, the stored diagnosis is stale and the view says so.
		if ok, wait := bk.CanEnd(wid, now); !ok {
			line := ""
			if decl, ok := k.Workload.Diagnosis(cand.code); ok {
				line = diag.Render(decl, cand.facts).Line()
			}
			bk.SetDampedReplace(wid, cand.code, line, wait, now)
			in.waitUntil(time.Duration(running)+wait+10*time.Millisecond, "diagnosis", "", "entry",
				fmt.Sprintf("%s: %s replaces its diagnosis once the damping bucket holds two", w.Name, cand.code))
			return nil
		}
	}
	bk.ClearDamped(wid)
	newID := ident.New()
	gen := view.Int(k.Instance, inst, "generation")
	ins := admission.DecisionRow{Op: "insert", Kind: "diagnosis", ID: newID, Name: inst.Name, Fields: map[string]json.RawMessage{
		"target": raw(wid.String()), "target_rev": raw(w.Rev.String()), "instance": raw(inst.ID.String()),
		"generation": raw(gen), "code": raw(cand.code), "state": raw("open"), "facts": raw(cand.facts)}}
	if !has {
		// A workload held before its first placement (R0113 only): no instance to name.
		ins.Name = w.Name + "/0"
		delete(ins.Fields, "instance")
		delete(ins.Fields, "generation")
	}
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
	bk.Spend(wid, cost, now)
	return nil
}

// loadBucket rebuilds a workload's bucket after a start, and refills it on a new revision.
func (c *Controllers) loadBucket(b *diag.Buckets, v store.View, w store.Object, now time.Time) error {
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

// candidate reads the instance's current generation in the evidence, at the running time now.
func (c *Controllers) candidate(in *invocation, w, inst store.Object, now runclock.Running) candidate {
	k, v := c.k, store.View(in.v)
	gen := view.Int(k.Instance, inst, "generation")
	ms := func(n int64) string { return strconv.FormatInt(n, 10) }
	facts := map[string]string{"workload": w.Name}
	// The instance's node is silent and its session has expired (R0117, plans/second-node.md,
	// slice P): no report about the instance can come, and nothing is placed again while a node
	// is only silent, so the instance stays where it is. Once the node has a connection open
	// again, its reports judge the instance as before: a fresh report of ready ends R0117, and
	// a failure replaces it. A held workload has R0113 instead, and a job that is done nothing.
	// A workload that declares cut_off: replace-now and mounts no volume (plans/release-12.md,
	// slice R) is placed again by controller:instances on another placeable node at the same
	// expiry, so R0117 opens on it only when no other node can take it. R0117's then says which.
	if st := view.Str(k.Instance, inst, "state"); st == "placed" || st == "backoff" {
		node := view.Str(k.Instance, inst, "node")
		s := in.silent(node)
		if s.expired(now) {
			facts["node"], facts["since"] = node, s.since.UTC().Format(time.RFC3339)
			mounts := view.FMounts(k.Workload, w)
			switch {
			case replaceNow(k, w):
				class := isolation(k, w)
				if nodes := in.placeableFor(class); len(nodes) > 0 {
					return candidate{unknown: fmt.Sprintf("node %s's session has expired, and %s declares cut_off: replace-now and mounts no volume: controller:instances places %s again on a placeable node (%s), and R0117 does not open",
						node, w.Name, inst.Name, strings.Join(nodes, ", "))}
				}
				facts["then"] = fmt.Sprintf("it declares cut_off: replace-now, and no other node can take it: no other node has a connection open that offers isolation class %s", class)
			case len(mounts) > 0:
				facts["then"] = fmt.Sprintf("it mounts volume %s, which is on node %s, so it stays there", mounts[0].Volume, node)
			case !s.seen:
				facts["then"] = fmt.Sprintf("nothing has been heard from node %s since this control plane started, and it stays there: nothing is placed again while a node is only silent", node)
			default:
				facts["then"] = fmt.Sprintf("it stays on node %s: nothing is placed again while a node is only silent, unless the workload says it may be, with the line cut_off: replace-now", node)
			}
			return candidate{code: "R0117", facts: facts}
		}
		if s.silent {
			then := fmt.Sprintf("when R0117 opens on %s", w.Name)
			if replaceNow(k, w) {
				then = fmt.Sprintf("when controller:instances places %s again on another node, since %s declares cut_off: replace-now, or R0117 opens on it if no other node can take it", inst.Name, w.Name)
			}
			in.waitObs("node.session", "for node %s's session to expire at %d ms on the running clock, %s: the node has had no connection open since %s. A connection from it ends the wait",
				node, time.Duration(s.until).Milliseconds(), then, s.since.UTC().Format(time.RFC3339))
		}
	}
	// Files withheld from the node's assignment set for the frame (plans/home-cluster.md, 1.2,
	// fix round): said at once, while the instance still runs, not only once a restart fails.
	if view.Str(k.Instance, inst, "state") == "placed" {
		if fr, ok := in.filesWithheld(inst.ID, gen); ok {
			facts["node"], facts["total"], facts["cap"] = fr.Node, strconv.Itoa(fr.Total), strconv.Itoa(fr.Cap)
			return candidate{code: "R0115", facts: facts}
		}
		// The instance needs a node its node's set could not name as a peer (R0118,
		// plans/release-12.md, decision 12): said while it runs, since what crosses is dropped
		// at both ends whatever its reports say.
		if p, ok := in.pathless(inst.ID, gen); ok {
			facts["node"], facts["other"], facts["why"], facts["lacking"] = p.Node, p.Other, p.Why, p.Lacking
			return candidate{code: "R0118", facts: facts}
		}
	}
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
		case x.FileError != "":
			// A declared file the node could not deliver (plans/home-cluster.md, 1.2).
			facts["path"], facts["node"], facts["error"] = x.FilePath, end.Node, x.FileError
			return candidate{code: "R0114", facts: facts}
		case x.Exit == nil:
			return candidate{} // stopped
		case x.Exit.OOMKilled:
			facts["memory"], facts["ran"] = ms(view.Int(k.Placement, p, "memory")), ms(x.Exit.RanMs)
			return candidate{code: "R0106", facts: facts}
		case view.Str(k.Placement, p, "lifecycle") == "job":
			if x.Exit.Code == 0 && !x.Exit.LostStatus && x.Exit.Signal == 0 {
				// The job finished (release 7: its instance is done): what was open ends.
				return candidate{ready: true}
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
	within := view.FInt(k.Workload, w, kinds.WorkloadReadyWithin)
	why := ""
	switch {
	case h.Stale:
		why = fmt.Sprintf("the last report about %s (node %s, report %d) is stale, and a stale report judges nothing", inst.Name, h.Node, h.Seq)
	case h.State == evidence.Unknown:
		why = fmt.Sprintf("no report about %s at generation %d has been counted in this run", inst.Name, gen)
	}
	switch {
	case h.State == evidence.Ready:
		return candidate{ready: true}
	case h.Stale && h.Exec.State == "running" && !h.Exec.Ready:
		// The report that said not ready went stale. The due time computed from it stands: it
		// is the same moment, and a fresh report is needed then to diagnose anything.
		if left := time.Duration(within-h.Exec.UpMs)*time.Millisecond - h.Age; left+c.o.Timing.Ping > 0 {
			in.waitReport(left, "workload", "ready_within",
				fmt.Sprintf("%s: not ready is diagnosed once it has run for %d ms, if a fresh report says so then; %s", w.Name, within, why))
		}
		return candidate{unknown: why}
	case h.State != evidence.NotReady || h.Exec.State != "running":
		return candidate{unknown: why}
	}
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

// removal is what R0119 needs of a workload's history of calls (plans/release-13.md, decision
// 18). since says a changeset removed a declared call after the start of the workload's last
// ready generation; stands, that one of those calls is still removed and the workload it named
// still exists, and then other, changeset, by and at are the newest such removal's. lifted says,
// when none stands, why the newest removal since does not.
type removal struct {
	since, stands            bool
	other, changeset, by, at string
	lifted                   string
}

// removedCall reads a workload's history of calls for R0119, from the store alone: nothing on
// the node is read. A removal is a revision whose calls lack a name its previous revision had.
// The workload it named is the one of that name in the workload's own tenant at the previous
// revision, by identity: one deleted and declared again under its name is another object, and
// the removal does not stand. Only the newest removal of each name is read.
func (c *Controllers) removedCall(in *invocation, w, inst store.Object) (removal, error) {
	v, k := store.View(in.v), c.k
	hist, err := v.History(w.ID)
	if err != nil {
		return removal{}, err
	}
	type event struct {
		name      string
		prev, cur store.Object
	}
	var evs []event // newest first
	seen := map[string]bool{}
	for i := len(hist) - 1; i > 0; i-- {
		cur, prev := hist[i], hist[i-1]
		if cur.Rev.Compare(w.Rev) > 0 {
			continue // after the revision read
		}
		var was, is []string
		view.FJSON(k.Workload, prev, kinds.WorkloadCalls, &was)
		view.FJSON(k.Workload, cur, kinds.WorkloadCalls, &is)
		for _, n := range was {
			if !slices.Contains(is, n) && !seen[n] {
				seen[n] = true
				evs = append(evs, event{n, prev, cur})
			}
		}
	}
	if len(evs) == 0 {
		return removal{}, nil
	}
	ready, err := c.lastReadyStart(in, w, inst, evs[len(evs)-1].cur.Index)
	if err != nil {
		return removal{}, err
	}
	var now []string
	view.FJSON(k.Workload, w, kinds.WorkloadCalls, &now)
	var out removal
	for _, e := range evs {
		// The test of "since the last ready generation": a removal at or before the start of
		// a generation known to have been ready does not count.
		if e.cur.Index.Compare(ready) <= 0 {
			continue
		}
		out.since = true
		if slices.Contains(now, e.name) {
			if out.lifted == "" {
				out.lifted = fmt.Sprintf("its call to %s, removed by changeset %s, is declared again", e.name, e.cur.Changeset)
			}
			continue
		}
		callee, err := v.ObjectAsOf(e.prev.Index, w.Tenant, k.Workload.Kind, e.name)
		if errors.Is(err, store.ErrNotFound) {
			continue
		}
		if err != nil {
			return removal{}, err
		}
		o, err := v.ObjectByID(callee.ID)
		if err != nil && !errors.Is(err, store.ErrNotFound) {
			return removal{}, err
		}
		if err != nil || o.State != store.Live {
			if out.lifted == "" {
				out.lifted = fmt.Sprintf("workload %s (%s), whose call changeset %s removed, is gone", e.name, callee.ID, e.cur.Changeset)
			}
			continue
		}
		out.stands = true
		out.other, out.changeset, out.by = e.name, e.cur.Changeset.String(), v.ActorName(e.cur.Writer)
		out.at = "index " + e.cur.Index.String()
		if ms, err := v.CommitTimeAt(e.cur.Index); err == nil {
			out.at = store.FormatTime(ms)
		}
		return out, nil
	}
	return out, nil
}

// lastReadyStart is the index at which the workload's last ready generation was placed, or the
// zero index when no generation placed after floor is known to have been ready. The plan reads
// it from the workload's outcomes: the generation that ran when a changeset to it last
// converged. controller:outcomes reads diagnosis, so this controller may not read outcome
// (P0801), and the generation is read from the instance's history instead. A generation is
// known ready when the node reported it ready for the settle time an outcome waits:
//   - an ended one, from the end its instance recorded (last_end's max_ready_for_ms): an exit,
//     a loss, a stop for a hold;
//   - the current one whose end is not recorded, from its reports in this run;
//   - one replaced by a new revision while it ran, which records no end: when it ran for its
//     ready_within and the settle time, on the running clock, and no diagnosis was open on the
//     workload when it was replaced. This stands in for the outcome its changeset converged.
func (c *Controllers) lastReadyStart(in *invocation, w, inst store.Object, floor rev.Index) (rev.Index, error) {
	v, k := store.View(in.v), c.k
	rows, err := v.History(inst.ID)
	if err != nil {
		return rev.Index{}, err
	}
	settle := c.o.Timing.Settle.Milliseconds()
	lastEnd := func(o store.Object) map[string]string {
		m := map[string]string{}
		view.JSON(k.Instance, o, "last_end", &m)
		return m
	}
	// Each generation's rows, oldest first: a restart writes the new generation and its
	// placement in one entry, so a generation's first row is where it was placed.
	type span struct {
		gen         int64
		first, last int
	}
	var gs []span
	for i, r := range rows {
		g := view.Int(k.Instance, r, "generation")
		if n := len(gs); n > 0 && gs[n-1].gen == g {
			gs[n-1].last = i
			continue
		}
		gs = append(gs, span{g, i, i})
	}
	for j := len(gs) - 1; j >= 0; j-- {
		s := gs[j]
		start := rows[s.first].Index
		if start.Compare(floor) <= 0 {
			break // placed before every removal: a removal after it counts either way
		}
		before := map[string]string{}
		if s.first > 0 {
			before = lastEnd(rows[s.first-1])
		}
		// This generation's end, when recorded, is in the next generation's first row (a loss,
		// a lift) or in its own last row (a failure's backoff, a hold, a job done).
		after := rows[s.last]
		if j+1 < len(gs) {
			after = rows[gs[j+1].first]
		}
		if e := lastEnd(after); !maps.Equal(e, before) {
			n, _ := strconv.ParseInt(e["max_ready_for_ms"], 10, 64)
			if e["ever_ready"] == "true" && n >= settle {
				return start, nil
			}
			continue
		}
		if j == len(gs)-1 {
			// The current generation: its reports, or the end counted before it is recorded.
			if x, ok := c.execOf(in, inst.ID, s.gen); ok && x.EverReady && x.MaxReadyForMs >= settle {
				return start, nil
			}
			continue
		}
		if view.Str(k.Instance, rows[s.last], "state") != "placed" {
			continue
		}
		next := rows[gs[j+1].first].Index
		a, err1 := v.RunningAt(start)
		b, err2 := v.RunningAt(next)
		if err1 != nil || err2 != nil || b-a < view.FInt(k.Workload, w, kinds.WorkloadReadyWithin)+settle {
			continue
		}
		open, err := c.openAt(in, w, next)
		if err != nil {
			return rev.Index{}, err
		}
		if !open {
			return start, nil
		}
	}
	return rev.Index{}, nil
}

// execOf is what the node said of one generation's execution in this run: its counted end, or
// its last counted report.
func (c *Controllers) execOf(in *invocation, inst ident.ID, gen int64) (nodeproto.Execution, bool) {
	if e, ok := in.ended(inst, gen); ok && !e.Lost {
		return e.Exec, true
	}
	h := in.health(inst, gen)
	return h.Exec, h.Node != ""
}

// openAt says whether a diagnosis of the workload was open at index at.
func (c *Controllers) openAt(in *invocation, w store.Object, at rev.Index) (bool, error) {
	v, k := store.View(in.v), c.k
	ds, err := view.Diagnoses(v, k, w.ID)
	if err != nil {
		return false, err
	}
	for _, d := range ds {
		if view.Str(k.Diagnosis, d, "state") != "open" && d.Index.Compare(at) < 0 {
			continue // ended before at
		}
		was, err := v.AsOf(at, d.ID)
		if errors.Is(err, store.ErrNotFound) {
			continue // opened after at
		}
		if err != nil {
			return false, err
		}
		if view.Str(k.Diagnosis, was, "state") == "open" {
			return true, nil
		}
	}
	return false, nil
}
