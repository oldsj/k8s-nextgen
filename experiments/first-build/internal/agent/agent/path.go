package agent

// The node's half of the path between nodes, fed by the control plane (plans/release-12.md,
// slice N). From each set's peers, the callers each assignment names, this node's own
// instances' calls and the gateway's backends on other nodes, the agent builds the description
// that internal/agent/nodepath applies: a peer for each node the set names, allowed the node's
// address and the instances there that the set names; for each local instance with something
// across, its callers and its calls; and node_calls, the gateway's backends that a peer allows,
// at the route's port (decision 9). This file touches no session and no machine, so its test
// runs anywhere (path_test.go); the agent's side is in pathnode.go.
//
// What the description leaves out, it says in a note, and the rest is applied:
//   - a peer that could not be applied as sent (its key, name, endpoint or node address), one
//     with this node's own key, and a second peer with a name, key or node address already given;
//   - from a peer, an address an interface of this node still holds, old generations included,
//     until that interface is gone (decision 15), and an address another peer is allowed;
//   - a caller that no peer allows, or that the peer allowing it does not name as its node;
//   - a port that is not TCP, and a call or a gateway backend that no peer allows, without a note:
//     it is on this node, or on one with no path (R0118 names that).

import (
	"fmt"
	"net/netip"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/agent/nodepath"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

// PathPort is the path's UDP port when the agent is given none (plans/release-12.md, decision 7).
const PathPort = 51820

// The cut tunnel's log line (plans/release-12.md, "Build log: the cut tunnel's log line"). Every
// pathLookEvery the agent reads each applied peer's latest handshake from the device, and logs one
// line when a peer in use passes no traffic and one when its handshake returns.
//
// WireGuard's own timers set the bounds. Every peer here has a persistent keepalive of 25 s
// (nodepath.Keepalive), so the device sends to each peer at least that often, idle or not, and
// the initiator of a session makes a new handshake once the session is 120 s old
// (REKEY_AFTER_TIME): a working peer's latest handshake is not much older than 120 s plus one
// keepalive. A session's keys are refused 180 s after its handshake (REJECT_AFTER_TIME), so a
// peer whose latest handshake is older than pathCutAfter passes no packet at all. A peer with no
// handshake yet was sent one at once, by the keepalive set when it was added, and one every 5 s
// after (REKEY_TIMEOUT); with none pathNeverAfter after it was added, six have gone unanswered.
const (
	pathLookEvery  = 5 * time.Second
	pathCutAfter   = 180 * time.Second
	pathNeverAfter = 30 * time.Second
)

// pathInput is what this node's half of the path is built from, read under the agent's lock.
type pathInput struct {
	Name   string       // this node's name
	Self   string       // this node's public key: a peer that has it is left out
	Prefix netip.Prefix // the cluster's /48
	Node   netip.Addr   // this node's address
	Port   int          // the device's UDP port
	Peers  []nodeproto.Peer
	// Instances are the set's instances whose execution on this node is live, with its veth.
	Instances []pathInstance
	// Held is every address that an interface of an execution on this node still holds, earlier
	// generations included. None is allowed from a peer (decision 15).
	Held []netip.Addr
	// Gateway is what the gateway on this node may open: each route's backend at the route's port.
	Gateway []netip.AddrPort
	// Keep: the device or the record of an apply is there. With no peer it stays, with none
	// (plans/release-12.md, Not settled 2, taken as (a)). Without it, no peer makes nothing (N.0).
	Keep bool
}

// pathInstance is one local instance as the path sees it.
type pathInstance struct {
	Address netip.Addr
	Veth    string
	Callers []nodeproto.Caller
	Calls   []nodeproto.Call
}

// pathDescription builds this node's half of the path. It returns nil when the set names no
// peer and nothing is there to keep, so that nothing is made; the notes on what it left out,
// one line each; and an error when what is left still could not be applied, in which case
// nothing is applied.
func pathDescription(in pathInput) (*nodepath.Description, []string, error) {
	var notes []string
	note := func(f string, a ...any) { notes = append(notes, fmt.Sprintf(f, a...)) }
	d := &nodepath.Description{Name: in.Name, Prefix: in.Prefix, Node: in.Node, ListenPort: in.Port, Peers: []nodepath.Peer{}}
	if len(in.Peers) == 0 {
		if !in.Keep {
			return nil, nil, nil
		}
		if err := d.Check(); err != nil {
			return nil, nil, err
		}
		return d, nil, nil
	}
	held := map[netip.Addr]bool{in.Node: true}
	for _, a := range in.Held {
		held[a] = true
	}
	for _, li := range in.Instances {
		held[li.Address] = true
	}
	// The peers, each checked alone, with its node address only.
	names, keys := map[string]bool{}, map[string]bool{}
	owner := map[netip.Addr]string{} // an allowed address, to the peer it is allowed from
	var peers []nodepath.Peer
	var sent [][]string // each kept peer's instances, as sent
	for _, p := range in.Peers {
		ep, err := netip.ParseAddrPort(p.Endpoint)
		if err != nil {
			note("peer %s: endpoint %q is not an address and a port; left out", p.Name, p.Endpoint)
			continue
		}
		na, err := netip.ParseAddr(p.NodeAddress)
		if err != nil {
			note("peer %s: node address %q is not an address; left out", p.Name, p.NodeAddress)
			continue
		}
		switch {
		case p.PublicKey != "" && p.PublicKey == in.Self:
			note("peer %s has this node's own public key; left out", p.Name)
			continue
		case names[p.Name]:
			note("peer %s: a second peer with this name; left out", p.Name)
			continue
		case keys[p.PublicKey]:
			note("peer %s: its public key is another peer's; left out", p.Name)
			continue
		case held[na]:
			note("peer %s: its node address %s is held on this node; left out", p.Name, na)
			continue
		case owner[na] != "":
			note("peer %s: its node address %s is peer %s's; left out", p.Name, na, owner[na])
			continue
		}
		pe := nodepath.Peer{Name: p.Name, PublicKey: p.PublicKey, Endpoint: ep, Node: na}
		one := nodepath.Description{Prefix: in.Prefix, Node: in.Node, ListenPort: in.Port, Peers: []nodepath.Peer{pe}}
		if err := one.Check(); err != nil {
			note("peer %s could not be applied as sent; left out: %v", p.Name, err)
			continue
		}
		names[p.Name], keys[p.PublicKey], owner[na] = true, true, p.Name
		peers = append(peers, pe)
		sent = append(sent, p.Instances)
	}
	// The instances each peer is allowed, once every peer's node address is known.
	for i := range peers {
		pe := &peers[i]
		for _, s := range sent[i] {
			a, err := netip.ParseAddr(s)
			switch {
			case err != nil || !a.Is6() || a.Zone() != "" || !in.Prefix.Contains(a):
				note("peer %s: instance address %q is not an address in the cluster's prefix; left out", pe.Name, s)
			case held[a]:
				note("peer %s: address %s is held by an execution on this node; kept out of the peer until its interface is gone", pe.Name, a)
			case owner[a] == pe.Name:
				// named twice: once is enough
			case owner[a] != "":
				note("peer %s: address %s is allowed from peer %s already; left out", pe.Name, a, owner[a])
			default:
				owner[a] = pe.Name
				pe.Instances = append(pe.Instances, a)
			}
		}
		sort.Slice(pe.Instances, func(x, y int) bool { return pe.Instances[x].Less(pe.Instances[y]) })
	}
	sort.Slice(peers, func(i, j int) bool { return peers[i].Name < peers[j].Name })
	d.Peers = peers
	// This node's instances with something across.
	insts := append([]pathInstance{}, in.Instances...)
	sort.Slice(insts, func(i, j int) bool { return insts[i].Address.Less(insts[j].Address) })
	for _, li := range insts {
		ni := nodepath.Instance{Address: li.Address, Interface: li.Veth}
		for _, c := range li.Callers {
			a, err := netip.ParseAddr(c.Address)
			if err != nil {
				note("instance %s: caller %q is not an address; left out", li.Address, c.Address)
				continue
			}
			o := owner[a]
			switch {
			case o == "":
				note("instance %s: caller %s on node %s is allowed from no peer; left out", li.Address, a, c.Node)
				continue
			case o != c.Node:
				note("instance %s: caller %s is named on node %s, but peer %s is allowed it; left out", li.Address, a, c.Node, o)
				continue
			}
			for _, p := range tcpPorts(c.Ports) {
				ni.Callers = append(ni.Callers, nodepath.Target{Address: a, Port: p})
			}
		}
		for _, c := range li.Calls {
			a, err := netip.ParseAddr(c.Address)
			if err != nil || owner[a] == "" {
				continue // on this node, or on a node with no path
			}
			for _, p := range tcpPorts(c.Ports) {
				ni.Calls = append(ni.Calls, nodepath.Target{Address: a, Port: p})
			}
		}
		ni.Callers, ni.Calls = sortTargets(ni.Callers), sortTargets(ni.Calls)
		if len(ni.Callers)+len(ni.Calls) > 0 {
			d.Instances = append(d.Instances, ni)
		}
	}
	for _, ap := range in.Gateway {
		if owner[ap.Addr()] != "" && ap.Port() > 0 {
			d.NodeCalls = append(d.NodeCalls, nodepath.Target{Address: ap.Addr(), Port: int(ap.Port())})
		}
	}
	d.NodeCalls = sortTargets(d.NodeCalls)
	if err := d.Check(); err != nil {
		return nil, notes, err
	}
	return d, notes, nil
}

// pathAllowed is every address a description's peers are allowed.
func pathAllowed(d *nodepath.Description) map[netip.Addr]bool {
	out := map[netip.Addr]bool{}
	if d == nil {
		return out
	}
	for i := range d.Peers {
		for _, p := range d.Peers[i].Allowed() {
			out[p.Addr()] = true
		}
	}
	return out
}

// tcpPorts is the TCP ports of a list, 1 to 65535: the path carries nothing else (N0-e).
func tcpPorts(ps []nodeproto.Port) []int {
	var out []int
	for _, p := range ps {
		if (p.Protocol == "" || p.Protocol == "tcp") && p.Port >= 1 && p.Port <= 65535 {
			out = append(out, p.Port)
		}
	}
	return out
}

// sortTargets sorts and removes repeats.
func sortTargets(ts []nodepath.Target) []nodepath.Target {
	sort.Slice(ts, func(i, j int) bool {
		if ts[i].Address != ts[j].Address {
			return ts[i].Address.Less(ts[j].Address)
		}
		return ts[i].Port < ts[j].Port
	})
	out := ts[:0]
	for i, t := range ts {
		if i == 0 || t != ts[i-1] {
			out = append(out, t)
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

// pathPeerFacts is what one look knows of one applied peer.
type pathPeerFacts struct {
	Name      string    // the peer's node
	Key       string    // its public key
	InUse     bool      // an instance here calls across to it or takes calls from it, or the gateway here sends to a backend there
	Handshake time.Time // its latest handshake, as the device gives it; zero: never
	Added     time.Time // when this process first applied it
}

// pathCut is a peer a look found cut: its node, and since when it has had no handshake.
type pathCut struct {
	Name  string
	Since time.Time
}

// pathPeerCut is the verdict on one peer at now: whether it passes no traffic, and since when.
// A peer not in use is never judged: with no call across, nothing is lost. A peer with a
// handshake is cut once that handshake is older than pathCutAfter, since the handshake; one with
// none is cut pathNeverAfter after it was added, since it was added.
func pathPeerCut(f pathPeerFacts, now time.Time) (bool, time.Time) {
	switch {
	case !f.InUse:
		return false, time.Time{}
	case f.Handshake.IsZero():
		if f.Added.IsZero() || now.Sub(f.Added) <= pathNeverAfter {
			return false, time.Time{}
		}
		return true, f.Added
	case now.Sub(f.Handshake) > pathCutAfter:
		return true, f.Handshake
	}
	return false, time.Time{}
}

// pathCutLines is one look over the applied peers. was is the peers the last look found cut, by
// key. It returns the lines to log, one for each peer whose verdict changed, and the peers cut
// now, for the next look: a line is logged once a change, not once a look.
func pathCutLines(was map[string]pathCut, peers []pathPeerFacts, now time.Time) ([]string, map[string]pathCut) {
	var lines []string
	cut := map[string]pathCut{}
	seen := map[string]bool{}
	stamp := func(t time.Time) string { return t.UTC().Format(time.RFC3339) }
	// age is rounded up to the next whole second: a peer is cut once its age is past the bound,
	// a whole number of seconds, so the age printed is always greater than the bound (cut to
	// whole seconds, 180.4 s read "180 s, past the bound of 180 s").
	age := func(t time.Time) int64 {
		d := now.Sub(t)
		return int64((d + time.Second - 1) / time.Second)
	}
	for _, f := range peers {
		seen[f.Key] = true
		c, since := pathPeerCut(f, now)
		before, wasCut := was[f.Key]
		switch {
		case c && wasCut:
			cut[f.Key] = before
		case c && f.Handshake.IsZero():
			cut[f.Key] = pathCut{f.Name, since}
			lines = append(lines, fmt.Sprintf("path: peer %s has had no handshake since it was added at %s (%d s, past the bound of %d s): every call across between this node and node %s fails",
				f.Name, stamp(since), age(since), int(pathNeverAfter.Seconds()), f.Name))
		case c:
			cut[f.Key] = pathCut{f.Name, since}
			lines = append(lines, fmt.Sprintf("path: peer %s has had no handshake since %s (%d s, past the bound of %d s): every call across between this node and node %s fails",
				f.Name, stamp(since), age(since), int(pathCutAfter.Seconds()), f.Name))
		case wasCut && f.InUse:
			lines = append(lines, fmt.Sprintf("path: peer %s has a handshake again at %s, after none since %s: calls across between this node and node %s pass again",
				f.Name, stamp(f.Handshake), stamp(before.Since), f.Name))
		case wasCut:
			lines = append(lines, fmt.Sprintf("path: peer %s is no longer reported: no call across uses it now", f.Name))
		}
	}
	var gone []string
	for k, c := range was {
		if !seen[k] {
			gone = append(gone, c.Name)
		}
	}
	sort.Strings(gone)
	for _, n := range gone {
		lines = append(lines, fmt.Sprintf("path: peer %s is no longer reported: it is not on the device now", n))
	}
	return lines, cut
}

// pathPeersOf is the facts of each peer of the applied description that the device lists. A peer
// is in use when one of its allowed addresses is a caller or a call of an instance here, or a
// node call of the gateway here. hs is each key's latest handshake (zero: never); added, when
// this process first applied each key.
func pathPeersOf(d *nodepath.Description, hs, added map[string]time.Time) []pathPeerFacts {
	if d == nil {
		return nil
	}
	used := map[netip.Addr]bool{}
	for _, in := range d.Instances {
		for _, t := range in.Callers {
			used[t.Address] = true
		}
		for _, t := range in.Calls {
			used[t.Address] = true
		}
	}
	for _, t := range d.NodeCalls {
		used[t.Address] = true
	}
	var out []pathPeerFacts
	for i := range d.Peers {
		pe := &d.Peers[i]
		h, on := hs[pe.PublicKey]
		if !on {
			continue // not on the device: the apply's own lines say why
		}
		f := pathPeerFacts{Name: pe.Name, Key: pe.PublicKey, Handshake: h, Added: added[pe.PublicKey]}
		for _, p := range pe.Allowed() {
			if used[p.Addr()] {
				f.InUse = true
				break
			}
		}
		out = append(out, f)
	}
	return out
}

// pathParseHandshakes reads `wg show DEVICE latest-handshakes`: on each line a key, a tab and a
// time in seconds since the epoch, 0 for never.
func pathParseHandshakes(out string) map[string]time.Time {
	hs := map[string]time.Time{}
	for _, l := range strings.Split(out, "\n") {
		k, v, ok := strings.Cut(strings.TrimSpace(l), "\t")
		if !ok || k == "" {
			continue
		}
		n, err := strconv.ParseInt(strings.TrimSpace(v), 10, 64)
		if err != nil {
			continue
		}
		var t time.Time
		if n > 0 {
			t = time.Unix(n, 0)
		}
		hs[k] = t
	}
	return hs
}
