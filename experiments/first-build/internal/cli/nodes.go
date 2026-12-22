package cli

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"strconv"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/api"
	"github.com/oldsj/k8s-nextgen/internal/diag"
	"github.com/oldsj/k8s-nextgen/internal/session"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// Node prints a node's session info: its recorded incarnation, its open session (empty when
// none is open) and its refusals since the control plane started. `node remove NAME` removes
// the node.
func Node(args []string) int {
	if len(args) > 0 && args[0] == "remove" {
		return nodeRemove(args[1:])
	}
	fs := flag.NewFlagSet("node", flag.ContinueOnError)
	field := fs.String("field", "", "print one value alone: incarnation, session, refusals, agent, expires_in_ms, key, run, classes, runtime, address, removed, protocol, mesh_key, mesh_endpoint, path, peers")
	cf := connFlags(fs)
	pos, err := Parse(fs, args)
	if err != nil || len(pos) != 1 {
		return usageErr("node", "usage: node NAME [--field F]")
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	in, err := c.Node(cx, pos[0])
	if err != nil {
		return fail(err)
	}
	vals := map[string]string{"name": in.Name, "incarnation": in.Incarnation, "agent": in.Agent, "session": in.Session,
		"refusals": strconv.Itoa(in.Refusals), "expires_in_ms": strconv.FormatInt(in.ExpiresInMs, 10),
		"replaced": strings.Join(in.Replaced, ","), "index": in.Index, "key": in.Key, "run": in.Run,
		"classes": strings.Join(in.Classes, ","), "runtime": in.Runtime, "address": in.Address, "removed": strconv.FormatBool(in.Removed),
		"protocol": strconv.Itoa(in.Protocol), "mesh_key": in.MeshKey, "mesh_endpoint": in.MeshEndpoint, "path": pathLine(in),
		"peers": strings.Join(in.Peers, ",")}
	if *field != "" {
		v, ok := vals[*field]
		if !ok {
			return usageErr("node", fmt.Sprintf("no field %q", *field))
		}
		fmt.Fprintln(Out, v)
		return ExitOK
	}
	sess := in.Session
	if sess == "" {
		sess = "none open"
	}
	fmt.Fprintf(Out, "node %s\n", in.Name)
	fmt.Fprintf(Out, "  incarnation  %s (agent %s, recorded at %s)\n", in.Incarnation, in.Agent, in.Index)
	if in.SessionNote != "" {
		fmt.Fprintf(Out, "  session      %s\n", in.SessionNote)
	} else {
		fmt.Fprintf(Out, "  session      %s; expires in %.1f s unless heard\n", sess, float64(in.ExpiresInMs)/1000)
	}
	fmt.Fprintf(Out, "  refusals     %d since the control plane started\n", in.Refusals)
	if in.Key != "" {
		fmt.Fprintf(Out, "  key          %s\n", in.Key)
	}
	if in.Run != "" {
		fmt.Fprintf(Out, "  run          %s; classes %s; runtime %s; address %s\n", in.Run, strings.Join(in.Classes, ","), in.Runtime, in.Address)
	}
	if in.Removed {
		fmt.Fprintf(Out, "  removed      yes; a new token enrols it again as a new node\n")
	}
	if len(in.Replaced) > 0 {
		fmt.Fprintf(Out, "  replaced     %s\n", strings.Join(in.Replaced, ", "))
	}
	for _, g := range in.Gateways {
		fmt.Fprintf(Out, "  gateway      %s\n", g)
	}
	for _, w := range in.Withheld {
		fmt.Fprintf(Out, "  not served   %s\n", w)
	}
	if !in.Removed && in.Incarnation != "" {
		key, ep := in.MeshKey, in.MeshEndpoint
		if key == "" {
			key = "none"
		}
		if ep == "" {
			ep = "none"
		}
		fmt.Fprintf(Out, "  path         %s; key %s; endpoint %s\n", pathLine(in), key, ep)
		if in.MeshNote != "" {
			fmt.Fprintf(Out, "  published    %s\n", in.MeshNote)
		}
		peers := "none"
		if len(in.Peers) > 0 {
			peers = strings.Join(in.Peers, ", ")
		}
		fmt.Fprintf(Out, "  peers        %s, in the last set built for it\n", peers)
	}
	return ExitOK
}

// pathLine says whether the node has a path to other nodes (release 12): "ready" when its
// agent speaks node protocol 16 and its record holds a key and an endpoint, or why not.
func pathLine(in session.Info) string {
	if in.PathNote != "" {
		return "none: " + in.PathNote
	}
	if in.Removed || in.Incarnation == "" {
		return "none"
	}
	return "ready"
}

// View prints a workload's view (plans/stage2.md, "The view"). Slice 6 adds the diagnosis
// lines.
func View(args []string) int {
	if len(args) > 0 && args[0] == "volume" { // backups.go
		return viewVolume(args[1:])
	}
	fs := flag.NewFlagSet("view", flag.ContinueOnError)
	tenant := fs.String("tenant", "", "the tenant's path, root/... (a bare name is under root)")
	field := fs.String("field", "", "print one value alone: ready, instance.id, instance.generation, instance.failures, instance.backoff_ms, instance.node, outcome.state, outcome.changeset, diagnosis.code, diagnosis.line, diagnosis.target_rev, diagnosis.declared, flips, address, ipv4, oom_kills, memory_peak, image_digest, instance.state, instance.finished, now, hold, hold.since, hold.by, hold.line")
	cf := connFlags(fs)
	pos, err := Parse(fs, args)
	if err != nil || len(pos) != 2 {
		return usageErr("view", "usage: view workload NAME --tenant T [--field F]")
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	w, err := c.View(cx, TenantPath(*tenant), pos[0], pos[1])
	if err != nil {
		return fail(err)
	}
	if *field != "" {
		v, ok := viewField(w, *field)
		if !ok {
			return usageErr("view", fmt.Sprintf("no field %q", *field))
		}
		fmt.Fprintln(Out, v)
		return ExitOK
	}
	fmt.Fprintf(Out, "workload %s %s rev %s %s in %s\n", w.Name, w.ID, w.Rev, w.State, w.Tenant)
	ready := w.Ready
	if h := w.Health; h != nil {
		ready += fmt.Sprintf(" (report %d from %s in session %s, %.1f s old; %s, ready for %.1f s)",
			h.Seq, h.Node, h.Session, float64(h.AgeMs)/1000, h.State, float64(h.ReadyForMs)/1000)
	}
	fmt.Fprintf(Out, "  ready     %s\n", ready)
	// The digest the node reported for the instance's generation: what runs, without being
	// asked for (plans/one-application.md, decision 9). A reference by tag is recorded nowhere
	// else. Under it, the reference the generation's placement declares, and why the two
	// digests differ when they do.
	if h := w.Health; h != nil && w.Instance != nil {
		img := h.Image
		if img == "" {
			img = "none reported yet"
		}
		fmt.Fprintf(Out, "  image     %s (generation %d, %s)\n", img, w.Instance.Generation, h.State)
		if l := declaredImageLine(cx, c, w.Instance.Placement, h.Image); l != "" {
			fmt.Fprintf(Out, "            %s\n", l)
		}
	}
	if h := w.Hold; h != nil {
		fmt.Fprintf(Out, "  hold      %s\n", h.Line())
	}
	if in := w.Instance; in != nil {
		at := " at "
		if in.State == "held" || in.State == "done" {
			at = ", placed at " // the index is the placement's, not the hold's or the end's
		}
		fmt.Fprintf(Out, "  instance  %s %s on %s, generation %d, %s%s%s; failures in a row %d",
			in.Name, in.ID, in.Node, in.Generation, in.State, at, in.PlacedAt, in.Failures)
		if in.BackoffMs > 0 {
			fmt.Fprintf(Out, ", backoff %.1f s", float64(in.BackoffMs)/1000)
			if in.State == "backoff" {
				fmt.Fprintf(Out, ", next retry in %.1f s", float64(in.RetryInMs)/1000)
			}
		}
		fmt.Fprintln(Out)
		if in.Finished != "" {
			fmt.Fprintf(Out, "  finished  %s\n", in.Finished)
		}
		if in.NotKnown != "" {
			fmt.Fprintf(Out, "            that state is %s\n", in.NotKnown)
		}
	} else {
		fmt.Fprintln(Out, "  instance  none placed yet")
	}
	if o := w.Outcome; o != nil {
		line := fmt.Sprintf("  outcome   changeset %s %s for rev %s", o.Changeset, o.State, o.TargetRev)
		if o.DecidedAt != "" {
			line = fmt.Sprintf("  outcome   changeset %s %s at %s for rev %s", o.Changeset, o.State, o.DecidedAt, o.TargetRev)
		}
		switch e := o.Evidence; {
		case e != nil && e["hold"] != "":
			line += fmt.Sprintf(": held (%s); %s", e["hold"], e["instance"])
		case e != nil && e["finished"] != "":
			line += fmt.Sprintf(": the job finished at generation %s on %s (%s)", e["done_generation"], e["node"], e["finished"])
		case e != nil && e["generation"] != "":
			line += fmt.Sprintf(": generation %s on %s, session %s, report %s, ready for %s ms", e["generation"], e["node"], e["session"], e["seq"], e["ready_for_ms"])
		case o.Reason != "":
			line += ": " + o.Reason
		}
		if o.NotKnown != "" {
			line = "  outcome   " + o.NotKnown + "\n            before it:" + strings.TrimPrefix(line, "  outcome  ")
		}
		fmt.Fprintln(Out, line)
	}
	for _, h := range w.Held {
		fmt.Fprintf(Out, "  held      %s\n", h)
	}
	if w.Now != "" {
		fmt.Fprintf(Out, "  now       %s\n", w.Now)
	}
	for _, vv := range w.Volumes {
		node, state := vv.Node, vv.State
		if node == "" {
			node = "not fixed yet"
		} else {
			node = "on node " + node
		}
		if state == "" {
			state = "not reported"
		}
		if vv.Error != "" {
			state += ": " + vv.Error
		}
		fmt.Fprintf(Out, "  volume    %s at %s, %s %s, %s, %s\n", vv.Name, vv.Path, vv.Class, diag.Bytes(vv.Size), node, state)
	}
	for i, l := range w.Output {
		label := ""
		if i == 0 {
			label = "output"
		}
		fmt.Fprintf(Out, "  %-9s %s\n", label, l)
	}
	if d := w.Diagnosis; d != nil {
		if d.NotKnown != "" {
			fmt.Fprintf(Out, "  %s; the diagnosis below was open then\n", d.NotKnown)
		}
		fmt.Fprintf(Out, "  %s\n", d.Line)
		if l := declaredLine(d.Declared, "workload", w.Name); l != "" {
			fmt.Fprintf(Out, "    %s\n", l)
		}
		for _, l := range d.More {
			fmt.Fprintf(Out, "    %s\n", l)
		}
		for _, l := range d.Live {
			fmt.Fprintf(Out, "    %s\n", l)
		}
		if d.Help != "" {
			fmt.Fprintf(Out, "    help: %s\n", d.Help)
		}
		if d.Damped != "" {
			fmt.Fprintf(Out, "    %s\n", d.Damped)
		}
	}
	return ExitOK
}

// declaredImageLine is the line under view's image line: the image reference the instance's
// placement declares, and what it says of the digest that runs. "" when the placement cannot
// be read. The node reports a manifest's digest and not its platform, so the line names the
// rule by which the two differ and not the platform: this release's node agent runs a digest
// other than the declared one only when the declared one is an index that lists it for linux
// on the node's architecture (internal/agent/image, agrees and indexLists).
func declaredImageLine(cx context.Context, c *api.Client, placement, runs string) string {
	if placement == "" {
		return ""
	}
	p, err := c.ObjectByID(cx, placement, "")
	if err != nil {
		return ""
	}
	var ref string
	for _, f := range p.Fields {
		if f.Name == "image" {
			_ = json.Unmarshal(f.Value, &ref)
		}
	}
	if ref == "" {
		return ""
	}
	_, digest, byDigest := strings.Cut(ref, "@")
	switch {
	case runs == "":
		return "declared " + ref
	case !byDigest:
		return fmt.Sprintf("declared %s, by tag: the digest above is the one the node ran for the tag, and nothing else records it", ref)
	case digest == runs:
		return fmt.Sprintf("declared %s, the digest that runs", ref)
	}
	return fmt.Sprintf("declared %s, an index: an index names one manifest for each platform, and a node runs a digest other than the declared one only when the declared one is an index that lists it for linux on the node's architecture; the node's report does not name the platform", ref)
}

func viewField(w view.Workload, name string) (string, bool) {
	in := w.Instance
	if in == nil {
		in = &view.Instance{}
	}
	o := w.Outcome
	if o == nil {
		o = &view.Outcome{}
	}
	switch name {
	case "ready":
		return w.Ready, true
	case "instance.id":
		return in.ID, true
	case "instance.generation":
		return strconv.FormatInt(in.Generation, 10), true
	case "instance.failures":
		return strconv.FormatInt(in.Failures, 10), true
	case "instance.backoff_ms":
		return strconv.FormatInt(in.BackoffMs, 10), true
	case "instance.node":
		return in.Node, true
	case "instance.state":
		return in.State, true
	case "address", "instance.address":
		return in.Address, true
	case "ipv4", "oom_kills", "memory_peak", "image_digest":
		h := w.Health
		if h == nil {
			return "", true
		}
		return map[string]string{"ipv4": h.IPv4, "oom_kills": strconv.FormatInt(h.OOMKills, 10),
			"memory_peak": strconv.FormatInt(h.MemoryPeak, 10), "image_digest": h.Image}[name], true
	case "outcome.state":
		return o.State, true
	case "outcome.changeset":
		return o.Changeset, true
	case "diagnosis.code":
		if w.Diagnosis == nil {
			return "", true
		}
		return w.Diagnosis.Code, true
	case "diagnosis.line":
		if w.Diagnosis == nil {
			return "", true
		}
		return w.Diagnosis.Line, true
	case "diagnosis.target_rev":
		if w.Diagnosis == nil {
			return "", true
		}
		return w.Diagnosis.TargetRev, true
	case "diagnosis.declared":
		if w.Diagnosis == nil {
			return "", true
		}
		return shownPosition(w.Diagnosis.Declared), true
	case "flips":
		return strconv.Itoa(w.Flips), true
	case "now":
		return w.Now, true
	case "instance.finished":
		return in.Finished, true
	case "hold", "hold.since", "hold.by", "hold.line":
		h := w.Hold
		if h == nil {
			return map[string]string{"hold": "none"}[name], true
		}
		return map[string]string{"hold": h.State, "hold.since": h.Since, "hold.by": h.By, "hold.line": h.Line()}[name], true
	}
	return "", false
}

// nodeRemove is `node remove NAME`: decision 5 of plans/stage4.md. The node's token must be
// removed first (token remove --node NAME). It prints `removed NAME`.
func nodeRemove(args []string) int {
	fs := flag.NewFlagSet("node remove", flag.ContinueOnError)
	cf := connFlags(fs)
	pos, err := Parse(fs, args)
	if err != nil || len(pos) != 1 {
		return usageErr("node", "usage: node remove NAME")
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	out, err := c.NodeRemove(cx, pos[0])
	if err != nil {
		return fail(err)
	}
	for _, l := range out.Enrolled {
		fmt.Fprintln(Out, l)
	}
	fmt.Fprintf(Out, "removed %s\n", out.Removed)
	return ExitOK
}
