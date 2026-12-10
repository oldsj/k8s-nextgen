package controllers

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strconv"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/decider"
	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/evidence"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/netaddr"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

var instancesP = authz.Principal{Controller: admission.Instances}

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
func (c *Controllers) reconcileInstance(ctx context.Context, wid ident.ID) error {
	v, w, gone, err := c.read(ctx, wid)
	if gone || err != nil {
		if gone {
			c.forget(wid)
		}
		return err
	}
	defer v.Close()
	if w.State == store.Retired {
		return nil // the outcomes controller forgets it once its delete's outcome converged
	}
	k := c.k
	if w.Kind != k.Workload.Kind {
		if w.Kind == k.Volume.Kind {
			return c.reconcileVolume(ctx, v, w)
		}
		return nil
	}
	inst, has, err := view.InstanceOf(v, k, wid)
	if err != nil {
		return err
	}
	if has {
		c.mu.Lock()
		c.byInst[inst.ID] = wid
		c.mu.Unlock()
	}
	if done, err := c.volumeContents(ctx, v, w, inst, has); done || err != nil {
		return err
	}
	d := admission.Decision{Tenant: w.Tenant, RequestID: ident.New(), Target: wid}
	if !has {
		if w.State != store.Live {
			return nil
		}
		nodes := c.o.Sessions.PlaceableFor(isolation(k, w))
		if len(nodes) == 0 {
			return nil // queued again when a node opens a session
		}
		node := nodes[0]
		pins, err := c.pins(v, w)
		if err != nil {
			return err
		}
		if fixed := pinnedNode(pins); fixed != "" {
			if !slices.Contains(nodes, fixed) {
				return nil // a pinned volume's node has no session: wait for it, never elsewhere
			}
			node = fixed
		}
		for _, pn := range pins {
			if pn.node == "" {
				return c.fixVolume(ctx, v, w, pn, node)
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
		return c.decide(ctx, v, instancesP, d)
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
		switch state {
		case "waiting":
			d.Reason = fmt.Sprintf("%s: stopped; its workload is retiring and it has no node", inst.Name)
		case "backoff":
			d.Reason = fmt.Sprintf("%s: stopped; its workload is retiring and no execution runs", inst.Name)
		case "placed":
			end, ok := c.o.Evidence.Ended(inst.ID, gen)
			if !ok {
				// A removed node reports nothing more: its instance is stopped by decision,
				// so the retirement completes (plans/controllers.md, slice 1).
				ns, rec, err := view.ReadNodeSession(v, k, node)
				if err != nil {
					return err
				}
				if !rec || !ns.Removed {
					return nil // the node is told to stop it; wait for its report
				}
				d.Reason = fmt.Sprintf("%s: stopped; its workload is retiring and node %s was removed, so execution %d is not waited for", inst.Name, node, gen)
				break
			}
			d.Reason = fmt.Sprintf("%s: stopped; execution %d %s on %s", inst.Name, gen, describe(end), node)
		default:
			return nil
		}
		d.Rows = []admission.DecisionRow{update(map[string]json.RawMessage{"state": raw("stopped")})}
		return c.decide(ctx, v, instancesP, d)
	}

	// A removed node's instances lose their placement at once and wait for a node (decision
	// 5 of plans/stage4.md); the instance keeps its identity and address.
	if state == "placed" || state == "backoff" {
		if ns, rec, err := view.ReadNodeSession(v, k, node); err != nil {
			return err
		} else if rec && ns.Removed {
			d.Reason = fmt.Sprintf("%s: node %s was removed; generation %d loses its placement and waits for a node", inst.Name, node, gen)
			d.Rows = []admission.DecisionRow{update(map[string]json.RawMessage{"state": raw("waiting")})}
			return c.decide(ctx, v, instancesP, d)
		}
	}
	if state == "waiting" {
		nodes := c.o.Sessions.PlaceableFor(isolation(k, w))
		if len(nodes) == 0 {
			return nil // queued again when a node opens a session
		}
		node = nodes[0]
		pins, err := c.pins(v, w)
		if err != nil {
			return err
		}
		if fixed := pinnedNode(pins); fixed != "" {
			if !slices.Contains(nodes, fixed) {
				return nil // R0111: the diagnoses controller names the volume
			}
			node = fixed
		}
		for _, pn := range pins {
			if pn.node == "" {
				return c.fixVolume(ctx, v, w, pn, node) // after volume replace --empty
			}
		}
		d.Reason = fmt.Sprintf("%s: placed again as generation %d on %s, after its node was removed", inst.Name, gen+1, node)
		d.Rows = restart("lost", 0)
		d.Rows[0].Fields["node"] = raw(node)
		return c.decide(ctx, v, instancesP, d)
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
			return c.decide(ctx, v, instancesP, d)
		}
	}

	switch state {
	case "placed":
		end, ok := c.o.Evidence.Ended(inst.ID, gen)
		if !ok {
			// The reset rule: one counted fresh report showing the instance ready for ResetAfter
			// resets the failures in a row.
			h := c.o.Evidence.Health(inst.ID, gen)
			readyFor := time.Duration(h.Exec.ReadyForMs) * time.Millisecond
			if failures > 0 && h.State == evidence.Ready && readyFor >= c.o.Timing.ResetAfter {
				d.Reason = fmt.Sprintf("%s: ready for %s at generation %d (session %s, report %d); failures in a row %d reset to 0",
					inst.Name, secs(readyFor), gen, h.Session, h.Seq, failures)
				d.Rows = []admission.DecisionRow{update(map[string]json.RawMessage{"failures": raw(0), "backoff_ms": raw(0)})}
				return c.decide(ctx, v, instancesP, d)
			}
			return nil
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
			return c.decide(ctx, v, instancesP, d)
		}
		failures++
		backoff := c.o.Timing.BackoffBase
		for i := int64(1); i < failures && backoff < c.o.Timing.BackoffCap; i++ {
			backoff *= 2
		}
		backoff = min(backoff, c.o.Timing.BackoffCap)
		d.Reason = fmt.Sprintf("%s: execution %d ended (%s); failures %d, backoff %s", inst.Name, gen, describe(end), failures, secs(backoff))
		d.Rows = []admission.DecisionRow{update(map[string]json.RawMessage{"state": raw("backoff"), "failures": raw(failures),
			"backoff_ms": raw(backoff.Milliseconds()), "last_end": raw(lastEnd(end))})}
		if err := c.decide(ctx, v, instancesP, d); err != nil {
			return err
		}
		c.instances.AddAfter(wid, backoff)
		return nil
	case "backoff":
		// The backoff ends at the running time of the entry that started it, plus backoff_ms.
		b := view.Int(k.Instance, inst, "backoff_ms")
		began, err := v.RunningAt(inst.Index)
		if err != nil {
			return err
		}
		if wait := time.Duration(began+b)*time.Millisecond - time.Duration(c.running()); wait > 0 {
			c.instances.AddAfter(wid, wait)
			return nil
		}
		d.Reason = fmt.Sprintf("%s: restart after backoff %s (failures %d) as generation %d on %s", inst.Name,
			secs(time.Duration(b)*time.Millisecond), failures, gen+1, node)
		d.Rows = restart("failure", b)
		return c.decide(ctx, v, instancesP, d)
	}
	return nil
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
// workload is queued again to be placed there.
func (c *Controllers) fixVolume(ctx context.Context, v store.View, w store.Object, pn pin, node string) error {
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
	if err := c.decide(ctx, v, instancesP, d); err != nil {
		return err
	}
	c.instances.Add(w.ID)
	return nil
}

// reconcileVolume is controller:instances for a retiring volume (plans/controllers.md, slice 1,
// decision 3). What holds a deleted volume is its volume_node while its state is fixed: the
// node may still hold the data in use. A retirement reads only the store, so the node's
// report becomes a decision here:
//   - aside, once no reference resolves to the volume any more (so the node has been told to
//     set it aside) and the node reports it set aside;
//   - lost, once the node was removed: its report is not waited for.
func (c *Controllers) reconcileVolume(ctx context.Context, v store.View, vol store.Object) error {
	if vol.State != store.Retiring {
		return nil
	}
	rec, ok, err := view.VolumeNodeRecord(v, c.k, vol.ID)
	if err != nil || !ok {
		return err
	}
	if st := view.Str(c.k.VolumeNode, rec, "state"); st != "" && st != "fixed" {
		return nil
	}
	node := view.Str(c.k.VolumeNode, rec, "node")
	d := admission.Decision{Tenant: vol.Tenant, RequestID: ident.New(), Target: vol.ID}
	set := func(state string) error {
		d.Rows = []admission.DecisionRow{{Op: "update", Kind: "volume_node", ID: rec.ID, Prev: rec.Rev,
			Fields: map[string]json.RawMessage{"state": raw(state)}}}
		return c.decide(ctx, v, instancesP, d)
	}
	if ns, has, err := view.ReadNodeSession(v, c.k, node); err != nil {
		return err
	} else if has && ns.Removed {
		d.Reason = fmt.Sprintf("volume %s: node %s was removed; its data there is lost to the cluster, and its report is not waited for", vol.Name, node)
		return set("lost")
	}
	refs, err := v.Referrers(vol.ID)
	if err != nil || len(refs) > 0 || c.o.Evidence == nil {
		return err // a retiring workload still refers to it: the node is not yet told to set it aside
	}
	if c.o.Evidence.Volume(node, vol.ID).State != "aside" {
		return nil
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
// done is true when it decided; the workload is queued again.
func (c *Controllers) volumeContents(ctx context.Context, v store.View, w, inst store.Object, has bool) (done bool, err error) {
	pins, err := c.pins(v, w)
	if err != nil {
		return false, err
	}
	for _, pn := range pins {
		switch {
		case pn.hasStale && has && view.Str(c.k.Instance, inst, "node") == view.Str(c.k.VolumeNode, pn.stale, "node") &&
			slices.Contains(c.o.Sessions.Placeable(), view.Str(c.k.VolumeNode, pn.stale, "node")):
			return true, c.fixVolume(ctx, v, w, pn, view.Str(c.k.VolumeNode, pn.stale, "node"))
		case pn.node != "" && c.o.Evidence != nil:
			rec, ok, err := view.VolumeNodeRecord(v, c.k, pn.vol.ID)
			if err != nil || !ok {
				return false, err
			}
			if view.Str(c.k.VolumeNode, rec, "contents") == "existing" {
				continue
			}
			st := c.o.Evidence.Volume(pn.node, pn.vol.ID).State
			if st != "made" && st != "attached" {
				continue
			}
			d := admission.Decision{Tenant: pn.vol.Tenant, RequestID: ident.New(), Target: pn.vol.ID,
				Reason: fmt.Sprintf("volume %s: node %s reports it %s; its data now exists there, and the node is told so", pn.vol.Name, pn.node, st),
				Rows: []admission.DecisionRow{{Op: "update", Kind: "volume_node", ID: rec.ID, Prev: rec.Rev,
					Fields: map[string]json.RawMessage{"contents": raw("existing")}}}}
			if err := c.decide(ctx, v, instancesP, d); err != nil {
				return true, err
			}
			c.instances.Add(w.ID)
			return true, nil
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

// decide closes the view the decision was made from, then sends the decision through
// decider.Do and logs it. The view is closed first because the store has few read
// connections and admission needs one: a worker must not hold one while its decision waits.
func (c *Controllers) decide(ctx context.Context, v store.View, p authz.Principal, d admission.Decision) error {
	v.Close()
	res, err := decider.Do(ctx, c.o.Admit, p, d)
	if err != nil {
		c.o.Logf("%s: decision refused, read again later: %v (%s)", p.Controller, err, d.Reason)
		return err
	}
	c.o.Logf("%s: %s at %s", p.Controller, d.Reason, res.Index)
	return nil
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
