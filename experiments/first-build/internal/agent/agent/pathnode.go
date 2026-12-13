//go:build linux

package agent

// The agent's side of the path between nodes (plans/release-12.md, slice N, node protocol 16).
//
//   - The key. At its start the agent makes path.key in its state directory, mode 0600, with
//     nodepath.EnsureKey, or reads it (decision 6). The key is made whether or not WireGuard is
//     on the machine; a new one comes only from deleting the file and restarting the agent.
//   - The hello. At each connection the agent looks for wg on its PATH and for the kernel's
//     wireguard module (loaded, built in, or a dry run of loading it). With both, and a session
//     that may speak 16, the hello publishes the key's public half and the endpoint ":PORT"
//     (decision 7: the control plane takes the address from the connection). Without them it
//     publishes no key, and logs one line that names what is missing, once per change. A key in
//     the hello is the agent's promise to enforce the path (decision 5).
//   - Each set. Its peers are kept, and the rules' rebuild that follows every set builds the
//     description (path.go) and applies it after the agent's own table, only when it differs
//     from what this process last applied. Nothing is applied before the first set of the
//     process, so a restarted agent leaves the path as it was until it is told otherwise, and
//     then its apply changes nothing (N.9). A node that is sent no peer and has no device makes
//     nothing (N.0); one whose last peer goes keeps its device with no peer (Not settled 2, (a)).
//   - The gateway. A backend on another node is ready as the set says (Backend.ready, decision
//     10) once an applied peer allows its address, and never before.
//   - A cut tunnel. Every 5 s the rules goroutine reads each applied peer's latest handshake
//     and logs one line when a peer in use has had none past the bound, and one when it has a
//     handshake again (pathLook; the bounds and the verdict are in path.go). The node's report
//     carries none of it: nextgen node still reads the path ready.
//   - Stopping. A stopped agent leaves the device, its peers and the rules (they are the
//     kernel's); S0102 and S0110 take them away with everything else, and S0110 the key too.

import (
	"encoding/json"
	"fmt"
	"net/netip"
	"os"
	"os/exec"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/agent/netns"
	"github.com/oldsj/k8s-nextgen/internal/agent/nodepath"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

// pathState is the agent's side of the path.
type pathState struct {
	// Set at the start, before any goroutine.
	pub    string // the public half of path.key; "" when it could not be made or read
	keyErr string
	// Under connect, which runs alone.
	helloNote string // the last line logged about the hello's key
	// Under ag.mu.
	set     bool                // a set has come since this process started
	peers   []nodeproto.Peer    // the last set's peers
	allowed map[netip.Addr]bool // the addresses the applied peers are allowed, for the gateway
	// Under ag.rulesMu.
	applied string // the description this process last applied, as JSON; "": none
	notes   string // the last notes logged
	errNote string // the last failure logged
	// The cut tunnel's log line (pathLook), under ag.rulesMu.
	added   map[string]time.Time // each applied peer's key, to when this process first applied it
	cut     map[string]pathCut   // the peers the last look found cut
	lookErr string               // the last failure of a look logged
}

// pathPort is the device's UDP port.
func (ag *Agent) pathPort() int {
	if ag.o.PathPort > 0 {
		return ag.o.PathPort
	}
	return PathPort
}

// pathKeyInit makes or reads the key at the agent's start.
func (ag *Agent) pathKeyInit() {
	pub, made, err := nodepath.EnsureKey(ag.o.Dir)
	switch {
	case err != nil:
		ag.path.keyErr = err.Error()
		ag.logf("path: no key: %v", err)
	case made:
		ag.path.pub = pub
		ag.logf("path: made the node's WireGuard key %s, mode 0600; public key %s", nodepath.KeyPath(ag.o.Dir), pub)
	default:
		ag.path.pub = pub
	}
}

// pathMissing says what this machine lacks to make the path, or "".
func (ag *Agent) pathMissing() string {
	if ag.path.pub == "" {
		return fmt.Sprintf("its key %s could not be made or read (%s)", nodepath.KeyPath(ag.o.Dir), ag.path.keyErr)
	}
	if _, err := exec.LookPath("wg"); err != nil {
		return "wg is not on the agent's PATH: install the wireguard-tools package (install node and install --join do) and restart the agent"
	}
	if !wireguardModule() {
		return "the kernel's wireguard module is not loaded, not built in, and modprobe --dry-run wireguard fails: this kernel has no WireGuard"
	}
	return ""
}

// wireguardModule reports whether the kernel has WireGuard: loaded or built in, or a dry run of
// loading its module passes.
func wireguardModule() bool {
	if _, err := os.Stat("/sys/module/wireguard"); err == nil {
		return true
	}
	return exec.Command("modprobe", "--dry-run", "--quiet", "wireguard").Run() == nil
}

// pathHello puts the key and the endpoint in the hello, when the session may speak 16 and the
// machine can make the path, and logs why not when it cannot, once per change.
func (ag *Agent) pathHello(h *nodeproto.Hello, pmax int) {
	if pmax < nodeproto.PathSince {
		return
	}
	var line string
	if why := ag.pathMissing(); why != "" {
		line = "path: the hello publishes no key, so this node has no path to another node: " + why
	} else {
		k, ep := ag.path.pub, fmt.Sprintf(":%d", ag.pathPort())
		h.MeshKey, h.MeshEndpoint = &k, &ep
		line = fmt.Sprintf("path: the hello publishes key %s and endpoint %s (UDP; the control plane takes the address from this connection)", k, ep)
	}
	if line != ag.path.helloNote {
		ag.path.helloNote = line
		ag.logf("%s", line)
	}
}

// pathTake keeps a set's peers. A session below 16 is sent none, and any it were sent are not
// taken (decision 11).
func (ag *Agent) pathTake(peers []nodeproto.Peer) {
	ag.mu.Lock()
	defer ag.mu.Unlock()
	if ag.proto < nodeproto.PathSince {
		peers = nil
	}
	ag.path.set, ag.path.peers = true, peers
}

// pathDevice reports whether the device is on the machine.
func pathDevice() bool {
	_, err := os.Stat("/sys/class/net/" + nodepath.Device)
	return err == nil
}

// pathWanted is the description for what is held now, and whether to apply it: never before the
// first set of this process, nor when it is what this process last applied. The caller holds
// ag.rulesMu.
func (ag *Agent) pathWanted(gw *netns.GatewayOut) (*nodepath.Description, bool) {
	in, ok := ag.pathInput(gw)
	if !ok {
		return nil, false
	}
	in.Keep = ag.path.applied != "" || pathDevice()
	d, notes, err := pathDescription(in)
	if n := strings.Join(notes, "\n"); n != ag.path.notes {
		ag.path.notes = n
		for _, l := range notes {
			ag.logf("path: %s", l)
		}
	}
	if err != nil {
		if m := err.Error(); m != ag.path.errNote {
			ag.path.errNote = m
			ag.logf("path: %s", strings.ReplaceAll(m, "\n", "; "))
		}
		return nil, false
	}
	if d == nil {
		return nil, false
	}
	b, _ := json.Marshal(d)
	return d, string(b) != ag.path.applied
}

// pathInput gathers what the description is built from.
func (ag *Agent) pathInput(gw *netns.GatewayOut) (pathInput, bool) {
	ag.mu.Lock()
	defer ag.mu.Unlock()
	if !ag.path.set || !ag.node.IsValid() || !ag.prefix.IsValid() {
		return pathInput{}, false
	}
	in := pathInput{Name: ag.o.Node, Self: ag.path.pub, Prefix: ag.prefix, Node: ag.node, Port: ag.pathPort(), Peers: ag.path.peers}
	if gw != nil {
		in.Gateway = gw.To
	}
	all := append([]*exe{}, ag.old...)
	for _, x := range ag.execs {
		all = append(all, x)
	}
	for _, x := range all {
		if x.r == nil || x.r.Veth == "" {
			continue
		}
		// An execution that ended has had its veth removed, unless its clean-up waits for the
		// welcome (adoption): its address stays out of every peer until the veth is gone.
		if x.ended {
			if _, err := os.Stat("/sys/class/net/" + x.r.Veth); err != nil {
				continue
			}
		}
		if a, err := netip.ParseAddr(x.r.Address); err == nil {
			in.Held = append(in.Held, a)
		}
	}
	for _, x := range ag.execs {
		if x.r == nil || x.ended || x.r.Veth == "" {
			continue
		}
		a, err := netip.ParseAddr(x.r.Address)
		if err != nil {
			continue
		}
		in.Instances = append(in.Instances, pathInstance{Address: a, Veth: x.r.Veth, Callers: x.a.Callers, Calls: x.a.Calls})
	}
	return in, true
}

// pathApply applies a description and logs what changed. A failure is logged once per change,
// and the next rebuild tries again. The caller holds ag.rulesMu.
func (ag *Agent) pathApply(d *nodepath.Description) {
	did, err := nodepath.Apply(d, ag.o.Dir)
	for _, l := range did {
		ag.logf("path: %s", l)
	}
	if err != nil {
		if m := err.Error(); m != ag.path.errNote {
			ag.path.errNote = m
			ag.logf("path: %s; tried again at the next rebuild of the rules", strings.ReplaceAll(m, "\n", "; "))
		}
		return
	}
	ag.path.errNote = ""
	if len(did) == 0 {
		ag.logf("path: no change: the path is as described (%d peers)", len(d.Peers))
	}
	b, _ := json.Marshal(d)
	ag.path.applied = string(b)
	added := map[string]time.Time{}
	for _, pe := range d.Peers {
		if t, ok := ag.path.added[pe.PublicKey]; ok {
			added[pe.PublicKey] = t
		} else {
			added[pe.PublicKey] = time.Now()
		}
	}
	ag.path.added = added
	allowed := pathAllowed(d)
	ag.mu.Lock()
	ag.path.allowed = allowed
	ag.mu.Unlock()
}

// pathRemove takes the device, its peers, routes and table away, and the record of the last
// apply, when the agent stops everything; after S0110 the key goes too.
func (ag *Agent) pathRemove(code string) {
	removed, _, err := nodepath.Remove(ag.o.Dir)
	for _, r := range removed {
		ag.logf("path: removed %s", r)
	}
	if err != nil {
		ag.logf("path: %v", err)
	}
	if code == "S0110" {
		if os.Remove(nodepath.KeyPath(ag.o.Dir)) == nil {
			ag.logf("path: removed the node's WireGuard key %s", nodepath.KeyPath(ag.o.Dir))
		}
	}
	ag.path.applied = ""
	ag.path.added, ag.path.cut = nil, nil
	ag.mu.Lock()
	ag.path.allowed = nil
	ag.mu.Unlock()
}

// pathLook reads each applied peer's latest handshake from the device and logs one line for each
// peer whose verdict changed (path.go, pathCutLines): a peer in use with no handshake past the
// bound, and its handshake again. It runs every pathLookEvery from the rules goroutine, and
// changes nothing on the machine. With no description applied by this process it reads nothing.
func (ag *Agent) pathLook() {
	ag.rulesMu.Lock()
	defer ag.rulesMu.Unlock()
	if ag.rulesOff || ag.path.applied == "" {
		return
	}
	var d nodepath.Description
	if err := json.Unmarshal([]byte(ag.path.applied), &d); err != nil || len(d.Peers) == 0 && len(ag.path.cut) == 0 {
		return
	}
	out, err := exec.Command("wg", "show", nodepath.Device, "latest-handshakes").Output()
	if err != nil {
		if m := err.Error(); m != ag.path.lookErr {
			ag.path.lookErr = m
			ag.logf("path: the peers' handshakes could not be read (wg show %s latest-handshakes: %v); tried again in %s", nodepath.Device, err, pathLookEvery)
		}
		return
	}
	ag.path.lookErr = ""
	lines, cut := pathCutLines(ag.path.cut, pathPeersOf(&d, pathParseHandshakes(string(out)), ag.path.added), time.Now())
	for _, l := range lines {
		ag.logf("%s", l)
	}
	ag.path.cut = cut
}

// pathReady is a backend's readiness for the gateway. A backend on another node carries it in
// the set (decision 10) and counts as ready only once an applied peer allows its address; one on
// this node is ready as its execution last reported.
func (ag *Agent) pathReady(b nodeproto.Backend, a netip.Addr, local map[ident.ID]bool) bool {
	if b.Ready == nil {
		return local[b.Instance]
	}
	ag.mu.Lock()
	defer ag.mu.Unlock()
	return *b.Ready && ag.path.allowed[a]
}
