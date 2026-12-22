// Package nodepath makes a node's half of the encrypted path between nodes (plans/second-node.md,
// decision 3, option A; slice N0): one kernel WireGuard device, a peer for each other node this
// node's instances need, allowed addresses only the node's address and the instances placed
// there, a route for each allowed address with this node's address as source, and one nft table
// whose rules check, on this node, what crosses the device. It is driven from a description in a
// file (`nextgen debug path`) until release 12 feeds it from the assignment.
//
// Three checks each hold alone:
//   - the caller's node: from an instance out to the device, only an address and port it holds a
//     call to (the forward chain, set calls, counter drop_out);
//   - WireGuard: a packet from a peer is accepted only when its source is one of that peer's
//     allowed addresses (the kernel's own check; the device's rx_frame_errors counts a refusal);
//   - the callee's node: from the device in to an instance, only a source, an instance and a port
//     the description names (the forward chain, set callers, counter drop_in).
//
// From the device to the node itself nothing new is accepted (the input chain, counter
// drop_node_in), and the node itself opens only what node_calls names (the output chain,
// counter drop_node_out).
package nodepath

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/netip"
	"sort"
	"strings"
)

// Device is the WireGuard device. Its name matches none of the agent's patterns (ngh*, ng-*).
const Device = "nextgen-wg"

// Table is the path's nft table, apart from the agent's inet nextgen.
const Table = "nextgen-path"

// DefaultMTU is the device's MTU when the description gives none: a path of 1,500 bytes less
// WireGuard's 80 bytes over IPv6 (plans/second-node.md, decision 3: set by hand, not measured).
const DefaultMTU = 1420

// Description is this node's half of the path, close to what slice C will send in the
// assignment: this node's address and listen port, its peers, and for each local instance who
// across may call it and what across it may call.
type Description struct {
	Name       string       `json:"name,omitempty"` // this node's name, for show
	Prefix     netip.Prefix `json:"prefix"`         // the cluster's /48
	Node       netip.Addr   `json:"node"`           // this node's address, in subnet 0
	ListenPort int          `json:"listen_port"`    // the device's UDP port
	MTU        int          `json:"mtu,omitempty"`  // the device's MTU; 0: DefaultMTU
	Peers      []Peer       `json:"peers"`
	Instances  []Instance   `json:"instances"`
	// NodeCalls is what the node itself may open across (the gateway's backends on other nodes).
	NodeCalls []Target `json:"node_calls,omitempty"`
}

// Peer is another node.
type Peer struct {
	Name      string         `json:"name"`
	PublicKey string         `json:"public_key"` // WireGuard's base64 public key
	Endpoint  netip.AddrPort `json:"endpoint"`   // its underlay address and UDP port
	Node      netip.Addr     `json:"node"`       // its node address
	// Instances are the addresses of the instances placed there that this node may reach or be
	// reached by. With Node, they are the peer's allowed addresses, each a /128.
	Instances []netip.Addr `json:"instances"`
}

// Instance is an instance placed on this node.
type Instance struct {
	Address   netip.Addr `json:"address"`
	Interface string     `json:"interface"` // its host-side veth, as internal/agent/netns names it
	// Callers are the sources across that may open a connection to this instance, each on one of
	// its ports.
	Callers []Target `json:"callers,omitempty"`
	// Calls are the addresses and ports across this instance may open a connection to.
	Calls []Target `json:"calls,omitempty"`
}

// Target is an address and a TCP port. In Callers the address is the caller's and the port this
// instance's; in Calls and NodeCalls both are the callee's.
type Target struct {
	Address netip.Addr `json:"address"`
	Port    int        `json:"port"`
}

// Parse reads a description: JSON, no unknown field, then Check.
func Parse(b []byte) (*Description, error) {
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.DisallowUnknownFields()
	var d Description
	if err := dec.Decode(&d); err != nil {
		return nil, fmt.Errorf("the description: %v", err)
	}
	if dec.More() {
		return nil, fmt.Errorf("the description: more than one JSON value")
	}
	if err := d.Check(); err != nil {
		return nil, err
	}
	return &d, nil
}

// mtu is the device's MTU.
func (d *Description) mtu() int {
	if d.MTU == 0 {
		return DefaultMTU
	}
	return d.MTU
}

// MSS is the TCP segment size clamped on the device: the MTU less IPv6's 40 bytes and TCP's 20.
func (d *Description) MSS() int { return d.mtu() - 60 }

// Check refuses a description that could not be applied as written, naming the field.
func (d *Description) Check() error {
	var errs []string
	bad := func(f string, a ...any) { errs = append(errs, fmt.Sprintf(f, a...)) }
	p := d.Prefix
	switch {
	case !p.IsValid() || !p.Addr().Is6() || p.Addr().Is4In6() || p.Bits() != 48 || p.Masked() != p:
		bad("prefix %q: the cluster's prefix is an IPv6 /48 with nothing set below it", p)
	}
	in := func(f string, a netip.Addr) {
		if !a.IsValid() || !a.Is6() || a.Zone() != "" {
			bad("%s %q: not an IPv6 address", f, a)
		} else if p.IsValid() && !p.Contains(a) {
			bad("%s %s: not in the cluster's prefix %s", f, a, p)
		}
	}
	port := func(f string, n int) {
		if n < 1 || n > 65535 {
			bad("%s %d: a port is 1 to 65535", f, n)
		}
	}
	in("node", d.Node)
	port("listen_port", d.ListenPort)
	if d.MTU != 0 && (d.MTU < 1280 || d.MTU > 9000) {
		bad("mtu %d: IPv6 needs 1280 at least; 9000 at most", d.MTU)
	}
	// owner maps each address across to the peer it is allowed from: one peer only, since
	// WireGuard keeps an allowed address on one peer and would move it silently.
	owner := map[netip.Addr]string{}
	names, keys := map[string]bool{}, map[string]bool{}
	for i, pe := range d.Peers {
		f := fmt.Sprintf("peers[%d]", i)
		if !nameOK(pe.Name) {
			bad("%s.name %q: letters, digits, '-', '.' and '_', at most 63", f, pe.Name)
		} else if names[pe.Name] {
			bad("%s.name %q: two peers have this name", f, pe.Name)
		}
		names[pe.Name] = true
		if !KeyOK(pe.PublicKey) {
			bad("%s.public_key: not a WireGuard key (base64 of 32 bytes)", f)
		} else if keys[pe.PublicKey] {
			bad("%s.public_key: two peers have this key", f)
		}
		keys[pe.PublicKey] = true
		if !pe.Endpoint.IsValid() || pe.Endpoint.Port() == 0 {
			bad("%s.endpoint %q: an address and a UDP port", f, pe.Endpoint)
		}
		in(f+".node", pe.Node)
		for j, a := range append([]netip.Addr{pe.Node}, pe.Instances...) {
			g := f + ".node"
			if j > 0 {
				g = fmt.Sprintf("%s.instances[%d]", f, j-1)
				in(g, a)
			}
			if !a.IsValid() {
				continue
			}
			if a == d.Node {
				bad("%s %s: this node's own address", g, a)
			} else if o, ok := owner[a]; ok {
				bad("%s %s: already allowed from peer %s", g, a, o)
			}
			owner[a] = pe.Name
		}
	}
	local := map[netip.Addr]bool{}
	ifs := map[string]bool{}
	for i, in1 := range d.Instances {
		f := fmt.Sprintf("instances[%d]", i)
		in(f+".address", in1.Address)
		if in1.Address == d.Node {
			bad("%s.address %s: this node's own address", f, in1.Address)
		} else if local[in1.Address] {
			bad("%s.address %s: two instances have this address", f, in1.Address)
		} else if o, ok := owner[in1.Address]; ok {
			bad("%s.address %s: also allowed from peer %s", f, in1.Address, o)
		}
		local[in1.Address] = true
		if !ifnameOK(in1.Interface) {
			bad("%s.interface %q: an interface name, 1 to 15 characters, no space, quote or '*'", f, in1.Interface)
		} else if in1.Interface == Device || ifs[in1.Interface] {
			bad("%s.interface %q: in use", f, in1.Interface)
		}
		ifs[in1.Interface] = true
		for j, t := range in1.Callers {
			g := fmt.Sprintf("%s.callers[%d]", f, j)
			port(g+".port", t.Port)
			if _, ok := owner[t.Address]; !ok {
				bad("%s.address %s: allowed from no peer, so it can never arrive", g, t.Address)
			}
		}
		for j, t := range in1.Calls {
			g := fmt.Sprintf("%s.calls[%d]", f, j)
			port(g+".port", t.Port)
			if _, ok := owner[t.Address]; !ok {
				bad("%s.address %s: allowed from no peer, so it has no route", g, t.Address)
			}
		}
	}
	for j, t := range d.NodeCalls {
		g := fmt.Sprintf("node_calls[%d]", j)
		port(g+".port", t.Port)
		if _, ok := owner[t.Address]; !ok {
			bad("%s.address %s: allowed from no peer, so it has no route", g, t.Address)
		}
	}
	if len(errs) > 0 {
		return fmt.Errorf("the description is refused, nothing was changed:\n  %s", strings.Join(errs, "\n  "))
	}
	return nil
}

// KeyOK reports whether s is a WireGuard key as wg prints one: standard base64 of 32 bytes.
func KeyOK(s string) bool {
	b, err := base64.StdEncoding.DecodeString(s)
	return err == nil && len(b) == 32 && base64.StdEncoding.EncodeToString(b) == s
}

func nameOK(s string) bool {
	if s == "" || len(s) > 63 {
		return false
	}
	for _, c := range s {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-' || c == '.' || c == '_') {
			return false
		}
	}
	return true
}

func ifnameOK(s string) bool {
	if s == "" || len(s) > 15 || s == "." || s == ".." {
		return false
	}
	return !strings.ContainsAny(s, " \t\n\"'*/\\:")
}

// Allowed is a peer's allowed addresses, each a /128, sorted: its node address and its
// instances. It is the whole of WireGuard's check: nothing else is ever allowed from a peer.
func (pe *Peer) Allowed() []netip.Prefix {
	out := []netip.Prefix{netip.PrefixFrom(pe.Node, 128)}
	for _, a := range pe.Instances {
		out = append(out, netip.PrefixFrom(a, 128))
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Addr().Less(out[j].Addr()) })
	return out
}

// AllowedIPs is the allowed-ips argument wg set is given for a peer: what the device is to hold.
func (d *Description) AllowedIPs(pe *Peer) string { return allowedArg(d, pe) }

// allowedArg is the allowed-ips argument wg set is given for a peer.
func allowedArg(d *Description, pe *Peer) string {
	var s []string
	for _, p := range pe.Allowed() {
		s = append(s, p.String())
	}
	return strings.Join(s, ",")
}

// Routes are the addresses routed into the device: every peer's allowed addresses.
func (d *Description) Routes() []netip.Addr {
	var out []netip.Addr
	for i := range d.Peers {
		for _, p := range d.Peers[i].Allowed() {
			out = append(out, p.Addr())
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Less(out[j]) })
	return out
}
