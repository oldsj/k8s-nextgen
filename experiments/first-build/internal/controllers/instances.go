package controllers

import (
	"encoding/json"
	"errors"
	"fmt"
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
	"github.com/oldsj/k8s-nextgen/internal/netaddr"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

func raw(x any) json.RawMessage { b, _ := json.Marshal(x); return b }

// reconcileInstance is controller:instances for one workload (plans/stage2.md, "Restarts,
// backoff and failures in a row"):
//   - a live workload with no instance gets one: a workload that mounts a volume on the
//     placeable node with the smallest name, any other on the placeable node with the least
//     declared memory placed on it, ties by name (placeOn);
//   - a counted end of the current execution is one decision: a lost execution records its
//     end and its restart together, with no backoff and no failure; any other end records the
//     failures in a row and the backoff;
//   - once the cluster's running time passes the backoff entry's plus backoff_ms, the restart is one decision: a new placement
//     generation on the same node;
//   - a revision that needs a new generation restarts the instance at once on the same node,
//     with reason revision, and resets its failures in a row; when it mounts a pinned volume
//     fixed on another node, on that node, waiting while that node has no session;
//   - one counted fresh report showing the instance ready for ResetAfter resets the failures
//     in a row (the reset rule);
//   - a retiring workload's instance is stopped once the node reports the stop or the
//     execution is gone, or at once if none is running;
//   - a held workload's instance (release 7, plans/recoverable.md, B1) leaves the node's set,
//     and is held once the node reports the stop, or at once if none is running; none is
//     placed while the hold stands, no failure is counted and no backoff runs. Lifting the
//     hold places a new generation on the same node, with reason lifted;
//   - a job whose process exits 0 is done: nothing is started again until a revision needs a
//     new generation, which runs it once more. A non-zero exit is a failure, as for a
//     service;
//   - an instance on a silent node stays there (R0117), unless its workload declares cut_off:
//     replace-now and mounts no volume: then, once the node's session has expired, it is
//     placed again on another placeable node, as its next generation with reason lost and no
//     failure counted (plans/release-12.md, slice R).
func (c *Controllers) reconcileInstance(in *invocation) error {
	v, w, wid := store.View(in.v), in.o, in.obj
	if w.State == store.Retired {
		c.noteOnHold(v, w, false)
		return in.nothing("%s is retired", w.Name)
	}
	k := c.k
	if w.Kind != k.Workload.Kind {
		if w.Kind == k.Volume.Kind {
			return c.reconcileVolume(in, w)
		}
		return in.nothing("it acts on a workload, and on a volume while it retires")
	}
	hold := view.FStr(k.Workload, w, kinds.WorkloadHold)
	held := hold != "" && hold != "none" && w.State == store.Live
	if in.dry == nil {
		c.noteOnHold(v, w, held)
	}
	inst, has, err := view.InstanceOf(v, k, wid)
	if err != nil {
		return err
	}
	if done, err := c.volumeContents(in, w, inst, has); done || err != nil {
		return err
	}
	d := admission.Decision{Tenant: w.Tenant, RequestID: ident.New(), Target: wid}
	if !has {
		if w.State != store.Live {
			return in.nothing("%s is %s and has no instance", w.Name, w.State)
		}
		if held {
			return in.waitRead("workload", "hold", "for the hold on %s to be lifted, to place it for the first time: it is held (%s), and none is placed while it is",
				w.Name, c.holdLine(in, w))
		}
		nodes := in.placeableFor(isolation(k, w))
		if len(nodes) == 0 {
			// Invoked again when a node opens a session.
			return in.waitObs("node.session", "for a node with a session that offers isolation class %s, to place %s for the first time: no node has one now",
				isolation(k, w), w.Name)
		}
		pins, err := c.pins(v, w)
		if err != nil {
			return err
		}
		fixed := pinnedNode(pins)
		if fixed != "" && !slices.Contains(nodes, fixed) {
			// A pinned volume's node has no session: wait for it, never elsewhere.
			return in.waitObs("node.session", "for node %s to have a session, to place %s for the first time: a pinned volume it mounts is fixed there, and it is placed nowhere else",
				fixed, w.Name)
		}
		done, err := c.placing(in)
		if err != nil {
			return err
		}
		node, why, err := c.placeOn(in, w, nodes)
		if err != nil {
			done(false)
			return err
		}
		if fixed != "" {
			node, why = fixed, fixedWhy(pins, fixed)
		}
		for _, pn := range pins {
			if pn.node == "" {
				done(false)
				return c.fixVolume(in, w, pn, node, why, "")
			}
		}
		instID, placeID, name := ident.New(), ident.New(), w.Name+"/0"
		addr, err := c.address(v, instID)
		if err != nil {
			done(false)
			return err
		}
		d.Reason = fmt.Sprintf("%s: first placement on %s, address %s%s", name, node, addr, why)
		d.Rows = []admission.DecisionRow{
			{Op: "insert", Kind: "instance", ID: instID, Name: name, Fields: map[string]json.RawMessage{
				"generation": raw(1), "placement": raw(placeID.String()), "state": raw("placed"), "node": raw(node), "address": raw(addr)}},
			{Op: "insert", Kind: "placement", ID: placeID, Name: name + ".1", Fields: map[string]json.RawMessage{
				"instance": raw(instID.String()), "node": raw(node), "generation": raw(1), "reason": raw("first")}},
		}
		// On condition that the workload is as it was read: a hold or a mount set after the
		// read refuses the placement (D0101), and it is decided again from the new revision.
		d.Unchanged = append(d.Unchanged, admission.Unchanged{ID: w.ID, Rev: w.Rev})
		err = in.decide(d)
		done(err == nil)
		return err
	}

	state := view.Str(k.Instance, inst, "state")
	gen := view.Int(k.Instance, inst, "generation")
	node := view.Str(k.Instance, inst, "node")
	failures := view.Int(k.Instance, inst, "failures")
	update := func(fields map[string]json.RawMessage) admission.DecisionRow {
		return admission.DecisionRow{Op: "update", Kind: "instance", ID: inst.ID, Prev: inst.Rev, Fields: fields}
	}
	restart := func(reason string, backoffMs int64) []admission.DecisionRow {
		placeID := ident.New()
		return []admission.DecisionRow{
			update(map[string]json.RawMessage{"generation": raw(gen + 1), "placement": raw(placeID.String()), "state": raw("placed")}),
			{Op: "insert", Kind: "placement", ID: placeID, Name: fmt.Sprintf("%s.%d", inst.Name, gen+1), Fields: map[string]json.RawMessage{
				"instance": raw(inst.ID.String()), "node": raw(node), "generation": raw(gen + 1), "reason": raw(reason), "backoff_ms": raw(backoffMs)}},
		}
	}

	if w.State == store.Retiring {
		// Of the decisions this function returns, one records an observation the node will
		// not repeat: the stop of a retiring instance's execution, below. The set no longer
		// carries the instance, so the node drops the execution at its next set once one
		// report has shown it stopped. That decision is never held (hold.go, decideObserved).
		// Every other end is read again: an execution that exited or was lost while its
		// generation is still in the set stays in the node's reports, or is started again
		// from the set; a stop decided from the store alone (no node, a backoff, a removed
		// node) reads the same after a restart.
		observed := false
		switch state {
		case "waiting":
			d.Reason = fmt.Sprintf("%s: stopped; its workload is retiring and it has no node", inst.Name)
		case "backoff":
			d.Reason = fmt.Sprintf("%s: stopped; its workload is retiring and no execution runs", inst.Name)
		case "placed":
			end, ok := in.ended(inst.ID, gen)
			if !ok {
				// A removed node reports nothing more: its instance is stopped by decision,
				// so the retirement completes (plans/controllers.md, slice 1).
				ns, rec, err := view.ReadNodeSession(v, k, node)
				if err != nil {
					return err
				}
				if !rec || !ns.Removed {
					// The node is told to stop it; wait for its report.
					in.waitObs("instance.execution", "for node %s to report that execution %d of %s has stopped: the node is told to stop it, and has not reported it. `node remove %s` also ends the wait, with the instance stopped by decision",
						node, gen, inst.Name, node)
					in.orRead("node_session", "state") // `node remove` is a change to the state of the node's session row
					return nil
				}
				d.Reason = fmt.Sprintf("%s: stopped; its workload is retiring and node %s was removed, so execution %d is not waited for", inst.Name, node, gen)
				break
			}
			d.Reason = fmt.Sprintf("%s: stopped; execution %d %s on %s", inst.Name, gen, describe(end), node)
			observed = true
		case "held":
			// An instance is held only once no execution of it runs: its node reported the
			// stop, or none ran (backoff, waiting).
			d.Reason = fmt.Sprintf("%s: stopped; its workload is retiring and it was held, with no execution running since the hold began", inst.Name)
		default:
			return in.nothing("%s is retiring and %s is %s: nothing is left to stop", w.Name, inst.Name, state)
		}
		d.Rows = []admission.DecisionRow{update(map[string]json.RawMessage{"state": raw("stopped")})}
		if observed {
			return in.decideObserved(d)
		}
		return in.decide(d)
	}

	if held {
		return c.holdInstance(in, w, inst, d, update)
	}
	if state == "held" {
		// The hold is lifted. A removed node's instance waits for a node, as below.
		if ns, rec, err := view.ReadNodeSession(v, k, node); err != nil {
			return err
		} else if rec && ns.Removed {
			d.Reason = fmt.Sprintf("%s: the hold is lifted at rev %s; node %s was removed, so it waits for a node", inst.Name, w.Rev, node)
			d.Rows = []admission.DecisionRow{update(map[string]json.RawMessage{"state": raw("waiting")})}
			return in.decide(d)
		}
		d.Reason = fmt.Sprintf("%s: the hold is lifted at rev %s; placed again as generation %d on %s", inst.Name, w.Rev, gen+1, node)
		d.Rows = restart("lifted", 0)
		d.Rows[0].Fields["failures"] = raw(0)
		d.Rows[0].Fields["backoff_ms"] = raw(0)
		return in.decide(d)
	}

	// A removed node's instances lose their placement at once and wait for a node (decision
	// 5 of plans/stage4.md); the instance keeps its identity and address.
	if state == "placed" || state == "backoff" {
		if ns, rec, err := view.ReadNodeSession(v, k, node); err != nil {
			return err
		} else if rec && ns.Removed {
			d.Reason = fmt.Sprintf("%s: node %s was removed; generation %d loses its placement and waits for a node", inst.Name, node, gen)
			d.Rows = []admission.DecisionRow{update(map[string]json.RawMessage{"state": raw("waiting")})}
			return in.decide(d)
		}
	}
	if state == "waiting" {
		nodes := in.placeableFor(isolation(k, w))
		if len(nodes) == 0 {
			// Invoked again when a node opens a session.
			return in.waitObs("node.session", "for a node with a session that offers isolation class %s, to place %s again: its node was removed, and no node has a session now",
				isolation(k, w), inst.Name)
		}
		pins, err := c.pins(v, w)
		if err != nil {
			return err
		}
		fixed := pinnedNode(pins)
		if fixed != "" && !slices.Contains(nodes, fixed) {
			// R0111: the diagnoses controller names the volume.
			return in.waitObs("node.session", "for node %s to have a session, to place %s again: a pinned volume it mounts is fixed there, and it is placed nowhere else",
				fixed, inst.Name)
		}
		done, err := c.placing(in)
		if err != nil {
			return err
		}
		var why string
		if node, why, err = c.placeOn(in, w, nodes); err != nil {
			done(false)
			return err
		}
		if fixed != "" {
			node, why = fixed, fixedWhy(pins, fixed)
		}
		for _, pn := range pins {
			if pn.node == "" {
				done(false)
				return c.fixVolume(in, w, pn, node, why, "") // after volume replace --empty
			}
		}
		d.Reason = fmt.Sprintf("%s: placed again as generation %d on %s, after its node was removed%s", inst.Name, gen+1, node, why)
		d.Rows = restart("lost", 0)
		d.Rows[0].Fields["node"] = raw(node)
		d.Unchanged = append(d.Unchanged, admission.Unchanged{ID: w.ID, Rev: w.Rev}) // as the first placement
		err = in.decide(d)
		done(err == nil)
		return err
	}

	// Replace now when declared (plans/release-12.md, slice R). A workload that declares
	// cut_off: replace-now and mounts no volume is placed again on another placeable node once
	// its node's session has expired: as its next generation, with reason lost and no failure
	// counted, at once even from a backoff. While the session has not expired it waits, and
	// with no other node placeable it stays, with R0117 open saying so. Any other workload
	// stays on a silent node (R0117). A held workload went to holdInstance above, and a job
	// that is done is neither placed nor in backoff, so both are left as they are. The old
	// node's set no longer holds the instance, so when that node returns it stops its copy;
	// until then two copies may run, which no decision here can prevent.
	if (state == "placed" || state == "backoff") && replaceNow(k, w) {
		if s := in.silent(node); s.silent {
			if !s.expired(in.running()) {
				return in.waitObs("node.session", "for node %s's session to expire at %d ms on the running clock, to place %s again on another node: %s declares cut_off: replace-now and mounts no volume, and %s. A connection from it ends the wait",
					node, time.Duration(s.until).Milliseconds(), inst.Name, w.Name, lastHeard(node, s))
			}
			nodes := in.placeableFor(isolation(k, w))
			if len(nodes) == 0 {
				// R0117 says no other node can take it. Invoked again when a node opens a session.
				return in.waitObs("node.session", "for another node with a session that offers isolation class %s, to place %s again: %s declares cut_off: replace-now, and %s and its session has expired; no other node has one now",
					isolation(k, w), inst.Name, w.Name, lastHeard(node, s))
			}
			done, err := c.placing(in)
			if err != nil {
				return err
			}
			from := node
			var why string
			if node, why, err = c.placeOn(in, w, nodes); err != nil {
				done(false)
				return err
			}
			d.Reason = fmt.Sprintf("%s: placed again as generation %d on %s: %s and its session has expired; %s declares cut_off: replace-now and mounts no volume, so it is not left there, and no failure is counted%s",
				inst.Name, gen+1, node, lastHeard(from, s), w.Name, why)
			d.Rows = restart("lost", 0) // restart's placement row reads node, now the one chosen
			d.Rows[0].Fields["node"] = raw(node)
			// On condition that the workload is still at the revision read: a changeset that
			// sets it to stay, gives it a mount or holds it after this read refuses the move
			// (D0101), and the controller reads again. And that the chosen node's record is too,
			// so a node removed after this read is not given the instance. Its connection
			// closing writes nothing, and is not a condition (silence.go).
			d.Unchanged = append(d.Unchanged, admission.Unchanged{ID: w.ID, Rev: w.Rev})
			if ns, rec, err := view.ReadNodeSession(v, k, node); err != nil {
				done(false)
				return err
			} else if rec {
				d.Unchanged = append(d.Unchanged, admission.Unchanged{ID: ns.Object.ID, Rev: ns.Object.Rev})
			}
			err = in.decide(d)
			done(err == nil)
			return err
		}
	}

	if state == "placed" || state == "backoff" || state == "done" {
		p, err := v.ObjectByID(view.ID(k.Instance, inst, "placement"))
		if err != nil {
			return err
		}
		if !derive.Runs(view.Named(k.Placement, p), view.Named(k.Workload, w)) {
			// A pinned volume the revision mounts keeps the instance on that volume's node, as at
			// a first placement: fixed on another node, the restart goes there, and waits for that
			// node while it has no session; fixed nowhere, it is fixed first on the node the
			// instance will run on. Two pinned volumes fixed on two nodes are refused at
			// admission (R0306); were they stored, the first fixed, in the mounts' order, decides.
			pins, err := c.pins(v, w)
			if err != nil {
				return err
			}
			from, why := node, ""
			if fixed := pinnedNode(pins); fixed != "" && fixed != node {
				if !slices.Contains(in.placeableFor(isolation(k, w)), fixed) {
					// Invoked again when a node opens a session. Generation gen stays where it is.
					return in.waitObs("node.session", "for node %s to have a session, to restart %s for revision %s: a pinned volume it mounts is fixed there, and it is placed nowhere else; generation %d stays on %s until then",
						fixed, inst.Name, w.Rev, gen, from)
				}
				node, why = fixed, fixedWhy(pins, fixed)
			}
			for _, pn := range pins {
				if pn.node == "" {
					return c.fixVolume(in, w, pn, node, why, fmt.Sprintf("for the restart of %s at revision %s, which mounts it", inst.Name, w.Rev))
				}
			}
			done := func(bool) {}
			if node != from {
				// The memory placed on two nodes changes: a choice by memory reads it after this.
				if done, err = c.placing(in); err != nil {
					return err
				}
				why = fmt.Sprintf("; it moves from node %s%s", from, why)
			}
			d.Reason = fmt.Sprintf("%s: revision %s needs a new generation; restart as generation %d on %s, failures in a row reset%s",
				inst.Name, w.Rev, gen+1, node, why)
			if state == "done" {
				d.Reason = fmt.Sprintf("%s: the job is done, and revision %s needs a new generation: it runs again as generation %d on %s%s",
					inst.Name, w.Rev, gen+1, node, why)
			}
			d.Rows = restart("revision", 0) // restart's placement row reads node, the volume's when it moves
			d.Rows[0].Fields["failures"] = raw(0)
			d.Rows[0].Fields["backoff_ms"] = raw(0)
			if node != from {
				d.Rows[0].Fields["node"] = raw(node)
			}
			// On condition that the workload is at the revision this restart names: a later one,
			// a hold among them, refuses it (D0101), and the restart is decided from that one.
			d.Unchanged = append(d.Unchanged, admission.Unchanged{ID: w.ID, Rev: w.Rev})
			err = in.decide(d)
			done(err == nil)
			return err
		}
	}

	switch state {
	case "placed":
		end, ok := in.ended(inst.ID, gen)
		if !ok {
			// The reset rule: one counted fresh report showing the instance ready for ResetAfter
			// resets the failures in a row.
			if failures == 0 {
				return in.nothing("%s is placed on %s as generation %d, with no failure in a row, and no report says its execution ended", inst.Name, node, gen)
			}
			h := in.health(inst.ID, gen)
			readyFor := time.Duration(h.Exec.ReadyForMs) * time.Millisecond
			if h.State == evidence.Ready && readyFor < c.o.Timing.ResetAfter {
				// A due time computed from the report: the reset is due once it has stayed ready.
				in.waitReport(c.o.Timing.ResetAfter-readyFor, "instance", "failures",
					fmt.Sprintf("%s: failures in a row reset once it has been ready for %s", inst.Name, secs(c.o.Timing.ResetAfter)))
				return nil
			}
			if h.State == evidence.Ready {
				d.Reason = fmt.Sprintf("%s: ready for %s at generation %d (session %s, report %d); failures in a row %d reset to 0",
					inst.Name, secs(readyFor), gen, h.Session, h.Seq, failures)
				d.Rows = []admission.DecisionRow{update(map[string]json.RawMessage{"failures": raw(0), "backoff_ms": raw(0)})}
				return in.decide(d)
			}
			return in.waitObs("instance.readiness", "for %s, generation %d on %s, to report ready: its failures in a row (%d) reset once it has been ready for %s. A report that its execution ended also ends the wait",
				inst.Name, gen, node, failures, secs(c.o.Timing.ResetAfter))
		}
		if end.Lost && !end.Dropped {
			// A first join, a takeover or a new boot: the node really restarted, so this is not a
			// failure.
			d.Reason = fmt.Sprintf("%s: execution %d lost: missing from node %s's inventory in session %s; restart at once as generation %d",
				inst.Name, gen, node, end.Session, gen+1)
			if end.Restarted {
				d.Reason = fmt.Sprintf("%s: execution %d lost: node %s restarted (session %s); restart at once as generation %d",
					inst.Name, gen, node, end.Session, gen+1)
			}
			d.Rows = restart("lost", 0)
			d.Rows[0].Fields["last_end"] = raw(lastEnd(end))
			return in.decide(d)
		}
		x := end.Exec
		plainStop := ""
		if !end.Lost && x.Exit == nil && x.State == "stopped" && x.PullError == "" && x.StartError == "" && x.VolumeMissing.IsZero() && x.FileError == "" {
			// A plain stop: the node stopped the execution itself, with no exit to report. When
			// the workload was held after this generation was placed and is lifted now, the
			// node's set had left it out: the hold was lifted before the stop was recorded, which
			// is not a failure. Otherwise the control plane did not ask for the stop, and it is a
			// failure like any other end, with backoff.
			p, err := v.ObjectByID(view.ID(k.Instance, inst, "placement"))
			if err != nil {
				return err
			}
			h, ok, err := heldSince(v, k, wid, p.Index)
			if err != nil {
				return err
			}
			if ok {
				d.Reason = fmt.Sprintf("%s: execution %d was stopped by node %s, whose set had left it out while the workload was held (rev %s, index %s, after generation %d was placed at %s); the hold is lifted, so it is placed again at once as generation %d, with no failure counted",
					inst.Name, gen, node, h.Rev, h.Index, gen, p.Index, gen+1)
				d.Rows = restart("lifted", 0)
				d.Rows[0].Fields["failures"] = raw(0)
				d.Rows[0].Fields["backoff_ms"] = raw(0)
				d.Rows[0].Fields["last_end"] = raw(lastEnd(end))
				return in.decide(d)
			}
			plainStop = fmt.Sprintf("execution %d was stopped by node %s, and the control plane did not ask for it: %s was not held since generation %d was placed at %s",
				gen, node, w.Name, gen, p.Index)
		}
		if x.Exit != nil && x.Exit.Code == 0 && !x.Exit.OOMKilled && !x.Exit.LostStatus && x.Exit.Signal == 0 {
			p, err := v.ObjectByID(view.ID(k.Instance, inst, "placement"))
			if err != nil {
				return err
			}
			if view.Str(k.Placement, p, "lifecycle") == "job" {
				// A job that exits 0 has finished (plans/stage2.md counts a failure only on a
				// job's non-zero exit). Before release 7 this was counted as a failure, and the
				// job was started again after a backoff, generation after generation.
				d.Reason = fmt.Sprintf("%s: execution %d finished (%s); the job is done, and is not started again until a revision needs a new generation",
					inst.Name, gen, describe(end))
				d.Rows = []admission.DecisionRow{update(map[string]json.RawMessage{"state": raw("done"), "failures": raw(0),
					"backoff_ms": raw(0), "last_end": raw(lastEnd(end))})}
				return in.decide(d)
			}
		}
		failures++
		backoff := c.o.Timing.BackoffBase
		for i := int64(1); i < failures && backoff < c.o.Timing.BackoffCap; i++ {
			backoff *= 2
		}
		backoff = min(backoff, c.o.Timing.BackoffCap)
		d.Reason = fmt.Sprintf("%s: execution %d ended (%s); failures %d, backoff %s", inst.Name, gen, describe(end), failures, secs(backoff))
		if plainStop != "" {
			d.Reason = fmt.Sprintf("%s: %s; failures %d, backoff %s", inst.Name, plainStop, failures, secs(backoff))
		}
		// due_ms is the due time of the restart, in the cluster's running time: a field of this
		// decision. The entry that records it invokes this controller again, which registers it.
		due := time.Duration(in.running()) + backoff
		d.Rows = []admission.DecisionRow{update(map[string]json.RawMessage{"state": raw("backoff"), "failures": raw(failures),
			"backoff_ms": raw(backoff.Milliseconds()), "due_ms": raw(due.Milliseconds()), "last_end": raw(lastEnd(end))})}
		return in.decide(d)
	case "backoff":
		// The backoff ends at the instance's due time, and never before the running time of
		// the entry that started it plus backoff_ms: the due time was read from the clock just
		// before that entry was given its own.
		b := view.Int(k.Instance, inst, "backoff_ms")
		began, err := v.RunningAt(inst.Index)
		if err != nil {
			return err
		}
		due := time.Duration(max(view.Int(k.Instance, inst, "due_ms"), began+b)) * time.Millisecond
		if due > time.Duration(in.running()) {
			in.waitUntil(due, "instance", "due_ms", "field", fmt.Sprintf("%s: restart after backoff %s (failures %d)", inst.Name,
				secs(time.Duration(b)*time.Millisecond), failures))
			return nil
		}
		d.Reason = fmt.Sprintf("%s: restart after backoff %s (failures %d) as generation %d on %s", inst.Name,
			secs(time.Duration(b)*time.Millisecond), failures, gen+1, node)
		d.Rows = restart("failure", b)
		return in.decide(d)
	case "done":
		return in.nothing("%s: the job is done (generation %d exited 0), and is not started again until a revision needs a new generation", inst.Name, gen)
	}
	return in.nothing("%s is %s", inst.Name, state)
}

// placing takes the lock that lets one live invocation at a time choose a node for a
// placement, since the choice reads the memory placed on each node and a placement chosen
// meanwhile would not be in its view. It does not wait for the lock while the invocation holds
// its view, one of the store's readers: when another invocation holds it, or when this view is
// older than the last placement chosen under it, it returns errPlaceBusy, and the runtime runs
// the invocation again shortly, from a newer view (runtime.go). done releases the lock; placed
// says a placement was committed, whose index the next choice must read. An evaluation for
// explain or a what-if takes no lock and is never turned away.
func (c *Controllers) placing(in *invocation) (done func(placed bool), err error) {
	if in.dry != nil {
		return func(bool) {}, nil
	}
	if !c.placeMu.TryLock() {
		return nil, errPlaceBusy
	}
	if c.placedAt.Compare(in.at) > 0 {
		c.placeMu.Unlock()
		return nil, errPlaceBusy
	}
	return func(placed bool) {
		if placed && in.committed.Compare(c.placedAt) > 0 {
			c.placedAt = in.committed
		}
		c.placeMu.Unlock()
	}, nil
}

// placeOn chooses the node for a placement of w among the placeable nodes (plans/second-node.md,
// decision 4, slice P). A workload that mounts a volume goes to the smallest name, as before:
// placement cannot tell which node has a volume group. Any other goes to the node with the
// least declared memory placed on it, ties by name. A node's placed memory is the memory of
// the current placement of each live instance placed on it or in backoff there, from the
// store; a held or done instance, or one waiting for a node, runs nothing and counts nothing.
// No node reports what it has free, so a node can still be filled past its memory, as before.
// why is the rule in words for the decision's reason, empty when one node is placeable.
//
// A tenant reads its own decisions (decisions, explain, view, history, subscribe), and a
// node's placed memory is summed over every tenant's workloads. So why carries no figure,
// count or name that depends on another tenant's workloads: it names the rule, and the
// reason names the node chosen. The figures are for the cluster's operator: a live choice
// prints them on the server's log, which no tenant's token reads, and root's scope reads every
// placement they are summed from. An evaluation for explain or a what-if prints nothing.
func (c *Controllers) placeOn(in *invocation, w store.Object, nodes []string) (node, why string, err error) {
	node = nodes[0]
	if len(nodes) == 1 {
		return node, "", nil
	}
	if len(view.FMounts(c.k.Workload, w)) > 0 {
		return node, fmt.Sprintf("; it mounts a volume, so it goes to the smallest name of the %d placeable nodes (%s), whatever memory is placed on each", len(nodes), strings.Join(nodes, ", ")), nil
	}
	placed, err := c.placedMemory(store.View(in.v), nodes)
	if err != nil {
		return "", "", err
	}
	figs := make([]string, 0, len(nodes))
	for _, n := range nodes {
		if placed[n] < placed[node] {
			node = n
		}
		figs = append(figs, n+" "+diag.Bytes(placed[n]))
	}
	if in.dry == nil {
		c.o.Logf("controller:instances: the node for workload %s (%s), read at %s: the declared memory placed on each placeable node, over every tenant: %s, so %s, the least (ties by name); its decision follows",
			w.Name, w.ID, in.at, strings.Join(figs, ", "), node)
	}
	return node, "; it goes to the placeable node with the least declared memory placed on it, ties by name", nil
}

// placedMemory is the declared memory placed on each of nodes (placeOn).
func (c *Controllers) placedMemory(v store.View, nodes []string) (map[string]int64, error) {
	k := c.k
	out := make(map[string]int64, len(nodes))
	for _, n := range nodes {
		insts, err := v.ByIndex(k.Instance.Kind, kinds.StrValue(n))
		if err != nil {
			return nil, err
		}
		for _, inst := range insts {
			if inst.State != store.Live || view.Str(k.Instance, inst, "node") != n {
				continue
			}
			if st := view.Str(k.Instance, inst, "state"); st != "placed" && st != "backoff" {
				continue
			}
			p, err := v.ObjectByID(view.ID(k.Instance, inst, "placement"))
			if errors.Is(err, store.ErrNotFound) {
				continue
			}
			if err != nil {
				return nil, err
			}
			out[n] += view.Int(k.Placement, p, "memory")
		}
	}
	return out, nil
}

// holdInstance is controller:instances for a held workload's instance. The instance left the
// node's set when the hold was set (view.Assignments), so the node stops its execution with
// the workload's stop grace. Once the node reports the stop, or at once when no execution
// runs, the instance is held: none is placed while the hold stands, its failures in a row and
// backoff are cleared, and its volumes stay fixed where they are. A job that is done stays
// done.
func (c *Controllers) holdInstance(in *invocation, w, inst store.Object, d admission.Decision,
	update func(map[string]json.RawMessage) admission.DecisionRow) error {
	v, k := store.View(in.v), c.k
	state := view.Str(k.Instance, inst, "state")
	gen := view.Int(k.Instance, inst, "generation")
	node := view.Str(k.Instance, inst, "node")
	fields := map[string]json.RawMessage{"state": raw("held"), "failures": raw(0), "backoff_ms": raw(0)}
	switch state {
	case "placed":
		end, ok := in.ended(inst.ID, gen)
		if !ok {
			ns, rec, err := view.ReadNodeSession(v, k, node)
			if err != nil {
				return err
			}
			if !rec || !ns.Removed {
				in.waitObs("instance.execution", "for node %s to report that execution %d of %s has stopped: %s is held (%s), so the node is told to stop it with its stop grace of %s, and none is placed after it until the hold is lifted. `node remove %s` also ends the wait",
					node, gen, inst.Name, w.Name, c.holdLine(in, w), secs(time.Duration(view.FInt(k.Workload, w, kinds.WorkloadStopGrace))*time.Millisecond), node)
				in.orRead("node_session", "state")
				return nil
			}
			d.Reason = fmt.Sprintf("%s: held; node %s was removed, so the stop of execution %d is not waited for, and none is placed until the hold is lifted", inst.Name, node, gen)
			d.Rows = []admission.DecisionRow{update(fields)}
			return in.decide(d)
		}
		// The node drops the execution once one report has shown it stopped, so this
		// observation is not repeated: the decision is never held (hold.go).
		d.Reason = fmt.Sprintf("%s: held; execution %d %s on %s, and none is placed until the hold is lifted; no failure is counted", inst.Name, gen, describe(end), node)
		fields["last_end"] = raw(lastEnd(end))
		d.Rows = []admission.DecisionRow{update(fields)}
		return in.decideObserved(d)
	case "backoff", "waiting":
		d.Reason = fmt.Sprintf("%s: held; no execution runs (it was in %s), and none is placed until the hold is lifted; its failures in a row and backoff are cleared", inst.Name, state)
		d.Rows = []admission.DecisionRow{update(fields)}
		return in.decide(d)
	case "done":
		return in.nothing("%s is held (%s); the job is done, and nothing runs", w.Name, c.holdLine(in, w))
	}
	return in.waitRead("workload", "hold", "for the hold on %s to be lifted: it is held (%s); generation %d of %s is stopped, none is placed, and it is not failing and not in backoff",
		w.Name, c.holdLine(in, w), gen, inst.Name)
}

// heldSince is the first revision of the workload, written after index since, that held it,
// and false when none did: its history is read, which is a read of the declared hold field.
func heldSince(v store.View, k view.Kinds, wid ident.ID, since rev.Index) (store.Object, bool, error) {
	hist, err := v.History(wid)
	if err != nil {
		return store.Object{}, false, err
	}
	for _, h := range hist {
		if h.Index.Compare(since) <= 0 {
			continue
		}
		if st := view.FStr(k.Workload, h, kinds.WorkloadHold); st != "" && st != "none" {
			return h, true, nil
		}
	}
	return store.Object{}, false, nil
}

// holdLine is a held workload's hold in words. Only explain's evaluation reads the history
// that says since when and by whom; an invocation names the reason alone.
func (c *Controllers) holdLine(in *invocation, w store.Object) string {
	st := view.FStr(c.k.Workload, w, kinds.WorkloadHold)
	if in.dry == nil {
		return st
	}
	if h, ok, err := view.HoldOf(in.v, c.k, w); err == nil && ok {
		return h.Line()
	}
	return st
}

// noteOnHold keeps the held workloads for status, from controller:instances' invocations: every
// workload is invoked at the start, and again at each change to it.
func (c *Controllers) noteOnHold(v store.View, w store.Object, held bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if !held {
		delete(c.onHold, w.ID)
		return
	}
	name := w.Name
	if t, err := v.TenantByID(w.Tenant); err == nil {
		name = t.Path + "/" + w.Name
	}
	c.onHold[w.ID] = name
}

// pin is one pinned volume a workload attaches, with its node: "" until the first placement
// fixes it.
type pin struct {
	vol  store.Object
	node string
	// stale is the volume's node record when `volume replace --empty` came after it: the
	// data there is acknowledged lost, so the next placement fixes the volume again.
	stale    store.Object
	hasStale bool
}

// pins lists the pinned volumes a workload attaches, in its mounts' order.
func (c *Controllers) pins(v store.View, w store.Object) ([]pin, error) {
	var out []pin
	for _, m := range view.FMounts(c.k.Workload, w) {
		vol, err := v.Object(w.Tenant, c.k.Volume.Kind, m.Volume)
		if errors.Is(err, store.ErrNotFound) {
			continue
		}
		if err != nil {
			return nil, err
		}
		if view.FStr(c.k.Volume, vol, kinds.VolumeClass) != "pinned" {
			continue
		}
		rec, ok, err := view.VolumeNodeRecord(v, c.k, vol.ID)
		if err != nil {
			return nil, err
		}
		p := pin{vol: vol}
		if ok {
			if view.Int(c.k.VolumeNode, rec, "replacement") < view.FInt(c.k.Volume, vol, kinds.VolumeReplacements) {
				p.stale, p.hasStale = rec, true
			} else {
				p.node = view.Str(c.k.VolumeNode, rec, "node")
			}
		}
		out = append(out, p)
	}
	return out, nil
}

// pinnedNode is the node a workload's pinned volumes keep it on: the first one fixed.
// fixedWhy is what a placement's reason says of the pinned volume that fixes its node.
func fixedWhy(pins []pin, node string) string {
	for _, p := range pins {
		if p.node == node {
			return fmt.Sprintf("; pinned volume %s, which it mounts, is fixed there", p.vol.Name)
		}
	}
	return ""
}

func pinnedNode(pins []pin) string {
	for _, p := range pins {
		if p.node != "" {
			return p.node
		}
	}
	return ""
}

// fixVolume records a pinned volume's node, once, before the placement that needs it. The
// entry that records it invokes this controller for the workload again, to be placed there.
// what names that placement; "" is the first placement of w.
func (c *Controllers) fixVolume(in *invocation, w store.Object, pn pin, node, why, what string) error {
	vol := pn.vol
	n := view.FInt(c.k.Volume, vol, kinds.VolumeReplacements)
	if what == "" {
		what = "for the first placement of " + w.Name
	}
	d := admission.Decision{Tenant: vol.Tenant, RequestID: ident.New(), Target: vol.ID,
		Reason: fmt.Sprintf("volume %s: fixed on node %s, %s", vol.Name, node, what),
		Rows: []admission.DecisionRow{{Op: "insert", Kind: "volume_node", Name: vol.Name,
			Fields: map[string]json.RawMessage{"node": raw(node), "replacement": raw(n)}}}}
	if pn.hasStale {
		d.Reason = fmt.Sprintf("volume %s: fixed again, empty, on node %s for %s, after volume replace --empty (its data on %s is lost)",
			vol.Name, node, w.Name, view.Str(c.k.VolumeNode, pn.stale, "node"))
		d.Rows = []admission.DecisionRow{{Op: "update", Kind: "volume_node", ID: pn.stale.ID, Prev: pn.stale.Rev,
			Fields: map[string]json.RawMessage{"node": raw(node), "replacement": raw(n), "contents": raw("new")}}}
	}
	d.Reason += why // how its node was chosen (placeOn)
	return in.decide(d)
}

// reconcileVolume is controller:instances for a retiring volume (plans/controllers.md, slice 1,
// decision 3). What holds a deleted volume is its volume_node while its state is fixed: the
// node may still hold the data in use. A retirement reads only the store, so the node's
// report becomes a decision here:
//   - aside, once no reference resolves to the volume any more (so the node has been told to
//     set it aside) and the node reports it set aside;
//   - lost, once the node was removed: its report is not waited for.
func (c *Controllers) reconcileVolume(in *invocation, vol store.Object) error {
	v := store.View(in.v)
	if vol.State != store.Retiring {
		return in.nothing("volume %s is %s: this controller acts on a volume only while it retires", vol.Name, vol.State)
	}
	rec, ok, err := view.VolumeNodeRecord(v, c.k, vol.ID)
	if err != nil {
		return err
	}
	if !ok {
		return in.nothing("volume %s was never fixed on a node: no node has anything to set aside", vol.Name)
	}
	node := view.Str(c.k.VolumeNode, rec, "node")
	if st := view.Str(c.k.VolumeNode, rec, "state"); st != "" && st != "fixed" {
		return in.nothing("volume %s on node %s is already recorded as %s", vol.Name, node, st)
	}
	d := admission.Decision{Tenant: vol.Tenant, RequestID: ident.New(), Target: vol.ID}
	set := func(state string) error {
		d.Rows = []admission.DecisionRow{{Op: "update", Kind: "volume_node", ID: rec.ID, Prev: rec.Rev,
			Fields: map[string]json.RawMessage{"state": raw(state)}}}
		return in.decide(d)
	}
	if ns, has, err := view.ReadNodeSession(v, c.k, node); err != nil {
		return err
	} else if has && ns.Removed {
		d.Reason = fmt.Sprintf("volume %s: node %s was removed; its data there is lost to the cluster, and its report is not waited for", vol.Name, node)
		return set("lost")
	}
	refs, err := v.Referrers(vol.ID)
	if err != nil {
		return err
	}
	if len(refs) > 0 {
		// A retiring workload still refers to it: the node is not yet told to set it aside.
		from := refs[0].From
		return in.waitRead("workload", kinds.FieldState, "for %s %s (%s) to be retired: it still refers to volume %s, so node %s is not yet told to set the volume aside",
			from.Name, from.ID, from.State, vol.Name, node)
	}
	if c.o.Evidence == nil {
		return in.nothing("this control plane keeps no reports")
	}
	if in.volume(node, vol.ID).State != "aside" {
		return in.waitObs("volume.state", "for node %s to report volume %s set aside: nothing refers to the volume any more, and the node is told to set it aside. `node remove %s` also ends the wait, with the data there recorded as lost",
			node, vol.Name, node)
	}
	d.Reason = fmt.Sprintf("volume %s: node %s reports it set aside for a later purge", vol.Name, node)
	return set("aside")
}

// volumeContents records what is known of a pinned volume's data, one decision at a time:
//   - once the volume's node reports it made or attached, its contents are existing, and every
//     later Assign tells the node so (Volume.existing): a node that then cannot find it reports
//     it missing (R0112) and never makes it empty;
//   - after volume replace --empty, while the instance stays on the volume's node (which
//     reported it missing), the volume is fixed again there with contents new, so the node
//     makes it empty at the instance's next start;
//   - a pinned volume fixed nowhere that a placed instance's workload mounts while it is held,
//     or whose hold was lifted with the instance still held, is fixed on the instance's node,
//     where the start after the hold goes (plans/one-application.md, slice R: `volume restore`
//     declares a volume again while its workloads are held).
//
// done is true when it decided; the entry invokes this controller for the workload again.
func (c *Controllers) volumeContents(in *invocation, w, inst store.Object, has bool) (done bool, err error) {
	v := store.View(in.v)
	pins, err := c.pins(v, w)
	if err != nil {
		return false, err
	}
	for _, pn := range pins {
		switch {
		case pn.hasStale && has && view.Str(c.k.Instance, inst, "node") == view.Str(c.k.VolumeNode, pn.stale, "node") &&
			slices.Contains(in.placeableFor(""), view.Str(c.k.VolumeNode, pn.stale, "node")):
			return true, c.fixVolume(in, w, pn, view.Str(c.k.VolumeNode, pn.stale, "node"), "", "")
		case !pn.hasStale && pn.node == "" && has && w.State == store.Live && c.heldPlaced(w, inst) &&
			slices.Contains(in.placeableFor(isolation(c.k, w)), view.Str(c.k.Instance, inst, "node")) &&
			(pinnedNode(pins) == "" || pinnedNode(pins) == view.Str(c.k.Instance, inst, "node")):
			// A pinned volume fixed nowhere, mounted by a placed workload. This case owns it while
			// the workload is held, or its hold is lifted with the instance still held: no
			// revision's restart runs then, and the start after the hold goes to the instance's
			// node with no pin read. Otherwise the revision's restart in reconcileInstance owns it,
			// since it can follow another pinned volume's node and wait for that node. It is fixed
			// only on the instance's node while that node has a session that offers the workload's
			// isolation class, and never while another pinned volume it mounts is fixed elsewhere:
			// then nothing fixes it here. On condition that the workload is at the revision read.
			node := view.Str(c.k.Instance, inst, "node")
			d := admission.Decision{Tenant: pn.vol.Tenant, RequestID: ident.New(), Target: pn.vol.ID,
				Reason: fmt.Sprintf("volume %s: fixed on node %s, for the start of %s after the hold on %s, at revision %s, which mounts it", pn.vol.Name, node, inst.Name, w.Name, w.Rev),
				Rows: []admission.DecisionRow{{Op: "insert", Kind: "volume_node", Name: pn.vol.Name,
					Fields: map[string]json.RawMessage{"node": raw(node), "replacement": raw(view.FInt(c.k.Volume, pn.vol, kinds.VolumeReplacements))}}}}
			d.Unchanged = append(d.Unchanged, admission.Unchanged{ID: w.ID, Rev: w.Rev})
			return true, in.decide(d)
		case pn.node != "" && c.o.Evidence != nil:
			rec, ok, err := view.VolumeNodeRecord(v, c.k, pn.vol.ID)
			if err != nil || !ok {
				return false, err
			}
			if view.Str(c.k.VolumeNode, rec, "contents") == "existing" {
				continue
			}
			st := in.volume(pn.node, pn.vol.ID).State
			if st != "made" && st != "attached" {
				continue
			}
			d := admission.Decision{Tenant: pn.vol.Tenant, RequestID: ident.New(), Target: pn.vol.ID,
				Reason: fmt.Sprintf("volume %s: node %s reports it %s; its data now exists there, and the node is told so", pn.vol.Name, pn.node, st),
				Rows: []admission.DecisionRow{{Op: "update", Kind: "volume_node", ID: rec.ID, Prev: rec.Rev,
					Fields: map[string]json.RawMessage{"contents": raw("existing")}}}}
			return true, in.decide(d)
		}
	}
	return false, nil
}

// heldPlaced says whether no revision's restart can decide inst's next node: its workload is
// held, or the hold is lifted and inst is still held, so the next start is the lift's, on the
// node inst is on.
func (c *Controllers) heldPlaced(w, inst store.Object) bool {
	hold := view.FStr(c.k.Workload, w, kinds.WorkloadHold)
	return (hold != "" && hold != "none") || view.Str(c.k.Instance, inst, "state") == "held"
}

// replaceNow says whether w may be placed again on another node while its node is only
// silent (plans/release-12.md, slice R): it declares cut_off: replace-now and mounts no volume.
// A workload with a mount that declares it is refused at plan (P0108); one stored before that
// refusal reads false here, and stays. Both controller:instances and controller:diagnoses ask it.
func replaceNow(k view.Kinds, w store.Object) bool {
	return view.FStr(k.Workload, w, kinds.WorkloadCutOff) == "replace-now" && len(view.FMounts(k.Workload, w)) == 0
}

// lastHeard says when node was last heard, from its silence, for a decision's words.
func lastHeard(node string, s silence) string {
	if !s.seen {
		return fmt.Sprintf("node %s has not been heard since this control plane started at %s", node, s.since.UTC().Format(time.RFC3339))
	}
	return fmt.Sprintf("node %s has not been heard since %s", node, s.since.UTC().Format(time.RFC3339))
}

// isolation is the workload's isolation class; a node must list it in its hello.
func isolation(k view.Kinds, w store.Object) string {
	if s := view.FStr(k.Workload, w, kinds.WorkloadIsolation); s != "" {
		return s
	}
	return "sandbox"
}

// address chooses a new instance's IPv6 address: subnet 1 of the cluster's prefix, from the
// instance's identity, at the first attempt no live instance holds.
func (c *Controllers) address(v store.View, inst ident.ID) (string, error) {
	held := map[string]bool{}
	recs, err := view.NodeSessions(v, c.k)
	if err != nil {
		return "", err
	}
	for _, ns := range recs {
		insts, err := v.ByIndex(c.k.Instance.Kind, kinds.StrValue(ns.Object.Name))
		if err != nil {
			return "", err
		}
		for _, in := range insts {
			if in.State != store.Retired {
				held[view.Str(c.k.Instance, in, "address")] = true
			}
		}
	}
	prefix := c.o.Sessions.Prefix()
	for i := 0; ; i++ {
		if a := netaddr.Instance(prefix, inst, i).String(); !held[a] {
			return a, nil
		}
	}
}

// describe is an execution's end in words: "exit 1 after ready 0.4 s".
func describe(e evidence.End) string {
	x := e.Exec
	switch {
	case e.Dropped:
		return fmt.Sprintf("lost: missing from node %s's reports after it acknowledged the set, in session %s", e.Node, e.Session)
	case e.Restarted:
		return "lost: node restarted"
	case e.Lost:
		return "lost"
	case x.PullError != "":
		return "image pull failed: " + x.PullError
	case x.StartError != "":
		return "the sandbox did not start: " + x.StartError
	case !x.VolumeMissing.IsZero():
		return "a pinned volume is missing: " + x.VolumeError
	case x.FileError != "":
		return "declared file " + x.FilePath + " was not delivered: " + x.FileError
	case x.Exit != nil && x.Exit.OOMKilled:
		return fmt.Sprintf("out of memory after %s", secs(time.Duration(x.Exit.RanMs)*time.Millisecond))
	case x.Exit != nil && x.EverReady:
		return fmt.Sprintf("exit %d%s after ready %s", x.Exit.Code, how(x.Exit), secs(time.Duration(x.MaxReadyForMs)*time.Millisecond))
	case x.Exit != nil:
		return fmt.Sprintf("exit %d%s after %s, never ready", x.Exit.Code, how(x.Exit), secs(time.Duration(x.Exit.RanMs)*time.Millisecond))
	case x.State == "stopped":
		return "stopped"
	}
	return x.State
}

// how names what ended a process when the code alone does not: " (killed)" for SIGKILL
// with no OOM kill, " (signal N)" for another signal, " (status lost)" when the supervisor
// was lost and the code is unknown.
func how(x *nodeproto.Exit) string {
	switch {
	case x.LostStatus:
		return " (status lost)"
	case x.Signal == 9:
		return " (killed)"
	case x.Signal > 0:
		return fmt.Sprintf(" (signal %d)", x.Signal)
	}
	return ""
}

func lastEnd(e evidence.End) map[string]string {
	x := e.Exec
	m := map[string]string{"reason": "stopped"}
	switch {
	case e.Restarted:
		m["reason"] = "restarted"
	case e.Lost:
		m["reason"] = "lost"
	case x.PullError != "":
		m["reason"], m["error"] = "pull", x.PullError
	case x.StartError != "":
		m["reason"], m["error"] = "start", x.StartError
	case !x.VolumeMissing.IsZero():
		m["reason"], m["error"] = "volume", x.VolumeError
	case x.FileError != "":
		m["reason"], m["error"], m["path"] = "file", x.FileError, x.FilePath
	case x.Exit != nil && x.Exit.OOMKilled:
		m["reason"] = "oom"
	case x.Exit != nil:
		m["reason"] = "exit"
	}
	if x.Exit != nil {
		m["code"] = strconv.Itoa(x.Exit.Code)
		m["ran_ms"] = strconv.FormatInt(x.Exit.RanMs, 10)
		m["oom"] = strconv.FormatBool(x.Exit.OOMKilled)
	}
	m["ever_ready"] = strconv.FormatBool(x.EverReady)
	m["max_ready_for_ms"] = strconv.FormatInt(x.MaxReadyForMs, 10)
	m["node"] = e.Node
	m["session"] = e.Session.String()
	return m
}

func secs(d time.Duration) string {
	return strconv.FormatFloat(d.Seconds(), 'f', -1, 64) + " s"
}
