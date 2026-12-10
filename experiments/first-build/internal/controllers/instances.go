package controllers

import (
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strconv"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/evidence"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/netaddr"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

func raw(x any) json.RawMessage { b, _ := json.Marshal(x); return b }

// reconcileInstance is controller:instances for one workload (plans/stage2.md, "Restarts,
// backoff and failures in a row"):
//   - a live workload with no instance gets one, on the placeable node with the smallest name;
//   - a counted end of the current execution is one decision: a lost execution records its
//     end and its restart together, with no backoff and no failure; any other end records the
//     failures in a row and the backoff;
//   - once the cluster's running time passes the backoff entry's plus backoff_ms, the restart is one decision: a new placement
//     generation on the same node;
//   - a revision that needs a new generation restarts the instance at once on the same node,
//     with reason revision, and resets its failures in a row;
//   - one counted fresh report showing the instance ready for ResetAfter resets the failures
//     in a row (the reset rule);
//   - a retiring workload's instance is stopped once the node reports the stop or the
//     execution is gone, or at once if none is running.
func (c *Controllers) reconcileInstance(in *invocation) error {
	v, w, wid := store.View(in.v), in.o, in.obj
	if w.State == store.Retired {
		return in.nothing("%s is retired", w.Name)
	}
	k := c.k
	if w.Kind != k.Workload.Kind {
		if w.Kind == k.Volume.Kind {
			return c.reconcileVolume(in, w)
		}
		return in.nothing("it acts on a workload, and on a volume while it retires")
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
		nodes := in.placeableFor(isolation(k, w))
		if len(nodes) == 0 {
			// Invoked again when a node opens a session.
			return in.waitObs("node.session", "for a node with a session that offers isolation class %s, to place %s for the first time: no node has one now",
				isolation(k, w), w.Name)
		}
		node := nodes[0]
		pins, err := c.pins(v, w)
		if err != nil {
			return err
		}
		if fixed := pinnedNode(pins); fixed != "" {
			if !slices.Contains(nodes, fixed) {
				// A pinned volume's node has no session: wait for it, never elsewhere.
				return in.waitObs("node.session", "for node %s to have a session, to place %s for the first time: a pinned volume it mounts is fixed there, and it is placed nowhere else",
					fixed, w.Name)
			}
			node = fixed
		}
		for _, pn := range pins {
			if pn.node == "" {
				return c.fixVolume(in, w, pn, node)
			}
		}
		instID, placeID, name := ident.New(), ident.New(), w.Name+"/0"
		addr, err := c.address(v, instID)
		if err != nil {
			return err
		}
		d.Reason = fmt.Sprintf("%s: first placement on %s, address %s", name, node, addr)
		d.Rows = []admission.DecisionRow{
			{Op: "insert", Kind: "instance", ID: instID, Name: name, Fields: map[string]json.RawMessage{
				"generation": raw(1), "placement": raw(placeID.String()), "state": raw("placed"), "node": raw(node), "address": raw(addr)}},
			{Op: "insert", Kind: "placement", ID: placeID, Name: name + ".1", Fields: map[string]json.RawMessage{
				"instance": raw(instID.String()), "node": raw(node), "generation": raw(1), "reason": raw("first")}},
		}
		return in.decide(d)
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
		default:
			return in.nothing("%s is retiring and %s is %s: nothing is left to stop", w.Name, inst.Name, state)
		}
		d.Rows = []admission.DecisionRow{update(map[string]json.RawMessage{"state": raw("stopped")})}
		if observed {
			return in.decideObserved(d)
		}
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
		node = nodes[0]
		pins, err := c.pins(v, w)
		if err != nil {
			return err
		}
		if fixed := pinnedNode(pins); fixed != "" {
			if !slices.Contains(nodes, fixed) {
				// R0111: the diagnoses controller names the volume.
				return in.waitObs("node.session", "for node %s to have a session, to place %s again: a pinned volume it mounts is fixed there, and it is placed nowhere else",
					fixed, inst.Name)
			}
			node = fixed
		}
		for _, pn := range pins {
			if pn.node == "" {
				return c.fixVolume(in, w, pn, node) // after volume replace --empty
			}
		}
		d.Reason = fmt.Sprintf("%s: placed again as generation %d on %s, after its node was removed", inst.Name, gen+1, node)
		d.Rows = restart("lost", 0)
		d.Rows[0].Fields["node"] = raw(node)
		return in.decide(d)
	}

	if state == "placed" || state == "backoff" {
		p, err := v.ObjectByID(view.ID(k.Instance, inst, "placement"))
		if err != nil {
			return err
		}
		if !derive.Runs(view.Named(k.Placement, p), view.Named(k.Workload, w)) {
			d.Reason = fmt.Sprintf("%s: revision %s needs a new generation; restart as generation %d on %s, failures in a row reset",
				inst.Name, w.Rev, gen+1, node)
			d.Rows = restart("revision", 0)
			d.Rows[0].Fields["failures"] = raw(0)
			d.Rows[0].Fields["backoff_ms"] = raw(0)
			return in.decide(d)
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
		failures++
		backoff := c.o.Timing.BackoffBase
		for i := int64(1); i < failures && backoff < c.o.Timing.BackoffCap; i++ {
			backoff *= 2
		}
		backoff = min(backoff, c.o.Timing.BackoffCap)
		d.Reason = fmt.Sprintf("%s: execution %d ended (%s); failures %d, backoff %s", inst.Name, gen, describe(end), failures, secs(backoff))
		// due_ms is the due time of the restart, in the cluster's running time: a field of this
		// decision. The entry that records it invokes this controller again, which registers it.
		due := time.Duration(c.running()) + backoff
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
		if due > time.Duration(c.running()) {
			in.waitUntil(due, "instance", "due_ms", "field", fmt.Sprintf("%s: restart after backoff %s (failures %d)", inst.Name,
				secs(time.Duration(b)*time.Millisecond), failures))
			return nil
		}
		d.Reason = fmt.Sprintf("%s: restart after backoff %s (failures %d) as generation %d on %s", inst.Name,
			secs(time.Duration(b)*time.Millisecond), failures, gen+1, node)
		d.Rows = restart("failure", b)
		return in.decide(d)
	}
	return in.nothing("%s is %s", inst.Name, state)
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
func (c *Controllers) fixVolume(in *invocation, w store.Object, pn pin, node string) error {
	vol := pn.vol
	n := view.FInt(c.k.Volume, vol, kinds.VolumeReplacements)
	d := admission.Decision{Tenant: vol.Tenant, RequestID: ident.New(), Target: vol.ID,
		Reason: fmt.Sprintf("volume %s: fixed on node %s, for the first placement of %s", vol.Name, node, w.Name),
		Rows: []admission.DecisionRow{{Op: "insert", Kind: "volume_node", Name: vol.Name,
			Fields: map[string]json.RawMessage{"node": raw(node), "replacement": raw(n)}}}}
	if pn.hasStale {
		d.Reason = fmt.Sprintf("volume %s: fixed again, empty, on node %s for %s, after volume replace --empty (its data on %s is lost)",
			vol.Name, node, w.Name, view.Str(c.k.VolumeNode, pn.stale, "node"))
		d.Rows = []admission.DecisionRow{{Op: "update", Kind: "volume_node", ID: pn.stale.ID, Prev: pn.stale.Rev,
			Fields: map[string]json.RawMessage{"node": raw(node), "replacement": raw(n), "contents": raw("new")}}}
	}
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
//     makes it empty at the instance's next start.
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
			return true, c.fixVolume(in, w, pn, view.Str(c.k.VolumeNode, pn.stale, "node"))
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
