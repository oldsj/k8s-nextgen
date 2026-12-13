package session

import (
	"encoding/base64"
	"fmt"
	"maps"
	"net/netip"
	"slices"
	"strconv"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/evidence"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/netaddr"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// The control plane's half of the path between nodes (plans/release-12.md, slice C). A node
// at protocol 16 publishes a WireGuard key and an endpoint in its Hello; open records them on
// its node_session, in the decision that records the rest. Each set a node is sent then names
// the peers its placements need and no others, each instance's callers on other nodes, and a
// backend's readiness on another node. A session below 16 is sent none of it, so its frames
// are what release 11 sends it. An instance that needs a node it has no path to is recorded
// for R0118, as files withheld for the frame are for R0115.

// mesh is what a Hello publishes for the path, as open records it.
type mesh struct {
	key      string // the WireGuard public key in base64, "" for none
	endpoint string // ADDR:PORT, "" for none
	note     string // why something sent was recorded as none, for the log and `node`
	protocol int    // the session's
}

// meshOf reads what a Hello publishes for the path. remote is the connection's source
// address. A session below 16 publishes nothing, whatever its Hello holds. A key that is not 32
// bytes in base64, or an endpoint that does not parse, is recorded as none, and note says why.
// An endpoint that gives only ":PORT" takes the source address, and a loopback source records
// none (decision 7): its agent dials the control plane on its own machine, where another node
// cannot reach it. An address the agent states is taken as given: an endpoint is not trusted,
// and a wrong one cuts the pair and exposes nothing.
func meshOf(h *nodeproto.Hello, protocol int, remote string) mesh {
	m := mesh{protocol: protocol}
	if protocol < nodeproto.PathSince {
		return m
	}
	var notes []string
	if h.MeshKey != nil && *h.MeshKey != "" {
		if b, err := base64.StdEncoding.DecodeString(*h.MeshKey); err == nil && len(b) == 32 && len(*h.MeshKey) == 44 {
			m.key = *h.MeshKey
		} else {
			notes = append(notes, "its key is not a WireGuard public key (32 bytes in 44 characters of base64), so none is recorded")
		}
	}
	if h.MeshEndpoint != nil && *h.MeshEndpoint != "" {
		ep := *h.MeshEndpoint
		if port, ok := strings.CutPrefix(ep, ":"); ok {
			p, err := strconv.ParseUint(port, 10, 16)
			src, serr := netip.ParseAddrPort(remote)
			switch {
			case err != nil || p == 0:
				notes = append(notes, fmt.Sprintf("its endpoint %q has no port from 1 to 65535, so none is recorded", ep))
			case serr != nil:
				notes = append(notes, fmt.Sprintf("its endpoint gives only a port, and the connection's source %q is not an address, so none is recorded", remote))
			case src.Addr().Unmap().IsLoopback() || src.Addr().IsUnspecified():
				notes = append(notes, "its endpoint gives only a port, and it reaches the control plane from loopback, so none is recorded")
			default:
				m.endpoint = netip.AddrPortFrom(src.Addr().Unmap().WithZone(""), uint16(p)).String()
			}
		} else {
			a, err := netip.ParseAddrPort(ep)
			switch {
			case err != nil || a.Port() == 0:
				notes = append(notes, fmt.Sprintf("its endpoint %q is not ADDR:PORT or :PORT, so none is recorded", ep))
			case a.Addr().Zone() != "" || a.Addr().IsUnspecified() || a.Addr().IsMulticast():
				notes = append(notes, fmt.Sprintf("its endpoint %q names no address another node can send to, so none is recorded", ep))
			default:
				m.endpoint = netip.AddrPortFrom(a.Addr().Unmap(), a.Port()).String()
			}
		}
	}
	m.note = strings.Join(notes, "; ")
	return m
}

// phrase is how a decision's reason names what a node published.
func (m mesh) phrase() string {
	key, ep := m.key, m.endpoint
	if key == "" {
		key = "none"
	}
	if ep == "" {
		ep = "none"
	}
	s := fmt.Sprintf("for the path between nodes, key %s and endpoint %s", key, ep)
	if m.protocol < nodeproto.PathSince {
		s += fmt.Sprintf(" (its agent speaks node protocol %d, below %d)", m.protocol, nodeproto.PathSince)
	}
	return s
}

// fields are the node_session fields that change to record m over the record ns: none when
// both are what it holds. An insert passes a zero record, so a node that publishes nothing
// writes the row release 11 writes.
func (m mesh) fields(ns view.NodeSession) map[string]string {
	out := map[string]string{}
	if m.key != ns.MeshKey {
		out["mesh_key"] = m.key
	}
	if m.endpoint != ns.MeshEndpoint {
		out["mesh_endpoint"] = m.endpoint
	}
	return out
}

// Pathless is an instance that needs a node its node's last assignment set could not give it
// as a peer: its node, its generation, the other node, why, in R0118's words, and the node the
// why names, which R0118's help says to install. The diagnoses controller opens R0118 on its
// workload while it is so (decision 12).
type Pathless struct {
	Node       string
	Generation int64
	Other      string
	Why        string
	Lacking    string // Other when the other node lacks the path, else Node
}

// pathSet is what one node's set carries for the path, and what it lacks.
type pathSet struct {
	peers   []nodeproto.Peer                // nil when none, so a set with none is what release 11 sends
	callers map[ident.ID][]nodeproto.Caller // by instance on this node
	ready   map[ident.ID]bool               // by backend on another node that has a path
	lacks   map[ident.ID]Pathless           // R0118: by instance on this node
}

// whyNoPath says why a node has no path, in R0118's words, or "" when it has one: it speaks
// 16, and its record holds a key and an endpoint. A node not heard since the control plane
// started is judged by its record alone, so one with no key there reads as having published
// none, whichever protocol it last spoke.
func whyNoPath(name string, rec view.NodeSession, protocol int, known bool) string {
	switch {
	case known && protocol < nodeproto.PathSince:
		return fmt.Sprintf("node %s's agent speaks node protocol %d, below %d", name, protocol, nodeproto.PathSince)
	case rec.MeshKey == "":
		return fmt.Sprintf("node %s published no key: its agent found no WireGuard (the wireguard-tools package or the kernel's module)", name)
	case rec.MeshEndpoint == "":
		return fmt.Sprintf("node %s published no endpoint: its agent reaches the control plane from loopback", name)
	}
	return ""
}

// protocolOf is a node's negotiated protocol from its last session's Hello, if it has had one
// since the control plane started.
func (r *Registry) protocolOf(node string) (int, bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	n := r.nodes[node]
	if n == nil || n.hello.run.IsZero() {
		return 0, false
	}
	return n.hello.protocol, true
}

// pathFor derives node's part of the path from the store at v, for a session at protocol.
// Peers, callers and readiness are filled only at 16 or above; what the node's instances lack
// is derived at every protocol, since R0118 names a node held below 16 too. With fewer than
// two joined nodes nothing can cross, and nothing more is read: one machine runs as before.
// A node whose token was removed (its actor is not live) is left out, as if it had been
// removed: it can open no session, and it has no node address to allow.
//
// Each reason is one placement fact read from the store (view.Path), and each is about this
// node: a peer is another node one of this node's instances calls, is called by, or is the
// backend or the gateway of a route with, and its allowed addresses are those instances'
// alone. A call is resolved inside its own tenant, so another tenant's calls give no reason.
func (r *Registry) pathFor(v store.View, node string, protocol int) (pathSet, error) {
	ps := pathSet{callers: map[ident.ID][]nodeproto.Caller{}, ready: map[ident.ID]bool{}, lacks: map[ident.ID]Pathless{}}
	all, err := view.NodeSessions(v, r.k)
	if err != nil {
		return ps, err
	}
	var joined []string
	recs := map[string]view.NodeSession{}
	for _, ns := range all {
		if !ns.Removed {
			joined = append(joined, ns.Object.Name)
			recs[ns.Object.Name] = ns.WithMesh(r.k)
		}
	}
	if len(joined) < 2 || !slices.Contains(joined, node) {
		return ps, nil
	}
	actors, err := view.NodeActors(v)
	if err != nil {
		return ps, err
	}
	var nodes []string
	for _, x := range joined {
		if _, ok := actors[x]; ok {
			nodes = append(nodes, x)
		}
	}
	if len(nodes) < 2 || !slices.Contains(nodes, node) {
		return ps, nil
	}
	slices.Sort(nodes)
	facts, err := view.Path(v, r.k, nodes)
	if err != nil {
		return ps, err
	}
	r.mu.Lock()
	prefix := r.prefix
	r.mu.Unlock()
	addrs, why := map[string]string{}, map[string]string{}
	for _, x := range nodes {
		addrs[x] = netaddr.Node(prefix, actors[x]).String()
		p, known := r.protocolOf(x)
		if x == node {
			p, known = protocol, true // this session's own
		}
		if w := whyNoPath(x, recs[x], p, known); w != "" {
			why[x] = w
		}
	}
	// A pair has a path when both nodes have one.
	path := func(m string) bool { return why[node] == "" && why[m] == "" }
	// allow is, for each other node with a reason, the addresses there this node may reach or
	// be reached from beside its node address; needs is, for each of this node's instances, the
	// other nodes it needs.
	allow := map[string]map[string]bool{}
	need := func(m string) map[string]bool {
		if allow[m] == nil {
			allow[m] = map[string]bool{}
		}
		return allow[m]
	}
	needs := map[ident.ID]map[string]bool{}
	needsOf := func(inst ident.ID, m string) {
		if needs[inst] == nil {
			needs[inst] = map[string]bool{}
		}
		needs[inst][m] = true
	}
	type callerKey struct {
		inst ident.ID
		addr string
	}
	callers := map[callerKey]*nodeproto.Caller{}
	addCaller := func(inst ident.ID, addr, from string, ports []nodeproto.Port) {
		k := callerKey{inst, addr}
		c := callers[k]
		if c == nil {
			c = &nodeproto.Caller{Address: addr, Node: from, Ports: []nodeproto.Port{}}
			callers[k] = c
		}
		for _, p := range ports {
			if !slices.Contains(c.Ports, p) {
				c.Ports = append(c.Ports, p)
			}
		}
	}
	for _, id := range slices.SortedFunc(maps.Keys(facts.Instances), ident.ID.Compare) {
		i := facts.Instances[id]
		for _, c := range i.Calls {
			callee := facts.Instances[c]
			switch {
			case i.Node == node && callee.Node != node:
				// This node's instance calls one there: the callee's address is allowed.
				need(callee.Node)[callee.Address] = true
				needsOf(i.ID, callee.Node)
			case i.Node != node && callee.Node == node:
				// One there calls this node's instance: the caller's address is allowed, and the
				// callee's assignment names it, with the callee's ports.
				need(i.Node)[i.Address] = true
				needsOf(callee.ID, i.Node)
				addCaller(callee.ID, i.Address, i.Node, callee.Ports)
			}
		}
	}
	for _, rt := range facts.Routes {
		b := facts.Instances[rt.Backend]
		switch {
		case rt.Gateway == node && b.Node != node:
			// This node's gateway sends requests to a backend there: its address is allowed. The
			// backend's own node records what it lacks, in its own set.
			need(b.Node)[b.Address] = true
		case rt.Gateway != node && b.Node == node:
			// A gateway there sends requests to this node's instance from that node's address,
			// which a peer always allows: the instance's assignment names it, on the route's port.
			need(rt.Gateway)
			needsOf(b.ID, rt.Gateway)
			addCaller(b.ID, addrs[rt.Gateway], rt.Gateway, []nodeproto.Port{{Port: rt.Port, Protocol: "tcp"}})
		}
	}
	// What this node's instances lack: for each, the first other node by name it has no path
	// to, and why, the other node's lack named before this node's own.
	for inst, ms := range needs {
		for _, m := range slices.Sorted(maps.Keys(ms)) {
			if path(m) {
				continue
			}
			w, lacking := why[m], m
			if w == "" {
				w, lacking = why[node], node
			}
			ps.lacks[inst] = Pathless{Node: node, Generation: facts.Instances[inst].Generation, Other: m, Why: w, Lacking: lacking}
			break
		}
	}
	if protocol < nodeproto.PathSince {
		return ps, nil
	}
	for _, m := range slices.Sorted(maps.Keys(allow)) {
		if !path(m) {
			continue
		}
		insts := slices.Sorted(maps.Keys(allow[m]))
		if insts == nil {
			insts = []string{}
		}
		ps.peers = append(ps.peers, nodeproto.Peer{Name: m, PublicKey: recs[m].MeshKey, Endpoint: recs[m].MeshEndpoint,
			NodeAddress: addrs[m], Instances: insts})
	}
	for k, c := range callers {
		if !path(c.Node) {
			continue
		}
		slices.SortFunc(c.Ports, func(a, b nodeproto.Port) int {
			if a.Port != b.Port {
				return a.Port - b.Port
			}
			return strings.Compare(a.Protocol, b.Protocol)
		})
		ps.callers[k.inst] = append(ps.callers[k.inst], *c)
	}
	for inst := range ps.callers {
		slices.SortFunc(ps.callers[inst], func(a, b nodeproto.Caller) int { return strings.Compare(a.Address, b.Address) })
	}
	for _, rt := range facts.Routes {
		b := facts.Instances[rt.Backend]
		if rt.Gateway == node && b.Node != node && path(b.Node) && r.o.Evidence != nil {
			ps.ready[b.ID] = r.o.Evidence.Health(b.ID, b.Generation).State == evidence.Ready
		}
	}
	return ps, nil
}

// apply puts the path into one node's set: callers into each assignment, readiness onto each
// backend on another node. The caller puts the peers into the Assign.
func (ps pathSet) apply(set []nodeproto.Assignment, gws []nodeproto.Gateway) {
	for i := range set {
		if cs := ps.callers[set[i].Instance]; len(cs) > 0 {
			set[i].Callers = cs
		}
	}
	for gi := range gws {
		for ri := range gws[gi].Routes {
			for bi := range gws[gi].Routes[ri].Backends {
				b := &gws[gi].Routes[ri].Backends[bi]
				if ready, ok := ps.ready[b.Instance]; ok {
					b.Ready = &ready
				}
			}
		}
	}
}

// names are the peers' names, for `node`.
func (ps pathSet) names() []string {
	out := []string{}
	for _, p := range ps.peers {
		out = append(out, p.Name)
	}
	return out
}

// setPathless records the instances on node whose set lacks a path they need, and returns
// each whose record began, ended or changed.
func (r *Registry) setPathless(node string, now map[ident.ID]Pathless) []ident.ID {
	r.mu.Lock()
	defer r.mu.Unlock()
	var changed []ident.ID
	for id, p := range r.pathless {
		if p.Node != node {
			continue
		}
		if q, ok := now[id]; !ok || q != p {
			delete(r.pathless, id)
			changed = append(changed, id)
		}
	}
	for id, p := range now {
		if q, ok := r.pathless[id]; !ok || q != p {
			if !slices.Contains(changed, id) {
				changed = append(changed, id)
			}
		}
		r.pathless[id] = p
	}
	return changed
}

// PathlessOf says whether the last assignment set built for inst's node recorded inst at
// generation gen as needing a node it has no path to (R0118).
func (r *Registry) PathlessOf(inst ident.ID, gen int64) (Pathless, bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	p, ok := r.pathless[inst]
	return p, ok && p.Generation == gen
}
