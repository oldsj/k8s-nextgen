package agent

// The node's half of the path, the part that touches no session and no machine (path.go): from a
// set's peers and callers, this node's instances' calls and the gateway's backends, to what the
// device and the path's table are to hold. The real agent between two machines is
// scripts/second-path.sh's (N.0 to N.10).

import (
	"net/netip"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/agent/nodepath"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

// Three nodes' worth of addresses in one /48, with two keys that are not this node's.
var (
	tPrefix = netip.MustParsePrefix("fd00:1:2::/48")
	tSelf   = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
	tKey2   = "AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI="
	tKey3   = "AwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwM="
	tN1     = netip.MustParseAddr("fd00:1:2::1")    // this node
	tN2     = netip.MustParseAddr("fd00:1:2::2")    // node-2
	tN3     = netip.MustParseAddr("fd00:1:2::3")    // node-3
	tI1     = netip.MustParseAddr("fd00:1:2:1::a1") // an instance here
	tJ1     = netip.MustParseAddr("fd00:1:2:1::b1") // another instance here, nothing across
	tI2     = netip.MustParseAddr("fd00:1:2:1::a2") // on node-2, calls i1
	tW2     = netip.MustParseAddr("fd00:1:2:1::c2") // on node-2, the gateway's backend
	tI3     = netip.MustParseAddr("fd00:1:2:1::a3") // on node-3, i1 calls it
)

func tPort(n int) []nodeproto.Port { return []nodeproto.Port{{Port: n, Protocol: "tcp"}} }

// tInput is node-1 with one peer, node-2: i2 there calls i1 here on 8080, and this node's gateway
// sends requests to w2 there on 9000. j1 here has nothing across.
func tInput() pathInput {
	return pathInput{
		Name: "node-1", Self: tSelf, Prefix: tPrefix, Node: tN1, Port: PathPort,
		Peers: []nodeproto.Peer{{Name: "node-2", PublicKey: tKey2, Endpoint: "192.0.2.2:51820", NodeAddress: tN2.String(),
			Instances: []string{tI2.String(), tW2.String()}}},
		Instances: []pathInstance{
			{Address: tI1, Veth: "ngh1", Callers: []nodeproto.Caller{{Address: tI2.String(), Node: "node-2", Ports: tPort(8080)}}},
			{Address: tJ1, Veth: "ngh2"},
		},
		Gateway: []netip.AddrPort{netip.AddrPortFrom(tW2, 9000), netip.AddrPortFrom(tI1, 8080)},
	}
}

func mustDesc(t *testing.T, in pathInput) *nodepath.Description {
	t.Helper()
	d, notes, err := pathDescription(in)
	if err != nil {
		t.Fatalf("pathDescription: %v (notes %q)", err, notes)
	}
	return d
}

// device is what the device is to hold: each peer's key, endpoint and allowed-ips argument.
func device(d *nodepath.Description) []string {
	var out []string
	for i := range d.Peers {
		pe := &d.Peers[i]
		out = append(out, pe.Name+" "+pe.PublicKey+" "+pe.Endpoint.String()+" "+d.AllowedIPs(pe))
	}
	return out
}

func TestPathFromASet(t *testing.T) {
	d := mustDesc(t, tInput())
	want := []string{"node-2 " + tKey2 + " 192.0.2.2:51820 " + tN2.String() + "/128," + tI2.String() + "/128," + tW2.String() + "/128"}
	if got := device(d); !reflect.DeepEqual(got, want) {
		t.Fatalf("the device:\n got  %q\n want %q", got, want)
	}
	// Each local instance with something across, with its interface: i1 takes i2 on 8080; j1,
	// with nothing across, is not listed.
	wantI := []nodepath.Instance{{Address: tI1, Interface: "ngh1", Callers: []nodepath.Target{{Address: tI2, Port: 8080}}}}
	if !reflect.DeepEqual(d.Instances, wantI) {
		t.Fatalf("instances: got %+v, want %+v", d.Instances, wantI)
	}
	// The gateway's backend across, at the route's port; the local one is not a node call.
	if want := []nodepath.Target{{Address: tW2, Port: 9000}}; !reflect.DeepEqual(d.NodeCalls, want) {
		t.Fatalf("node calls: got %+v, want %+v", d.NodeCalls, want)
	}
	// The rules hold the caller, the node call and nothing for j1.
	rs := nodepath.Ruleset(d)
	for _, s := range []string{tI2.String() + ` . "ngh1" . ` + tI1.String() + ` . 8080`, tW2.String() + ` . 9000`} {
		if !strings.Contains(rs, s) {
			t.Errorf("the path's table lacks %q:\n%s", s, rs)
		}
	}
	if strings.Contains(rs, `"ngh2"`) {
		t.Errorf("the path's table names j1's interface, which has nothing across:\n%s", rs)
	}
	if got := pathAllowed(d); len(got) != 3 || !got[tN2] || !got[tI2] || !got[tW2] {
		t.Errorf("the addresses the gateway counts as across: %v", got)
	}
}

func TestPathUnchangedWhenTheSetRepeats(t *testing.T) {
	a := mustDesc(t, tInput())
	// The same set again, its lists in another order and a peer's instance named twice.
	in := tInput()
	in.Peers[0].Instances = []string{tW2.String(), tI2.String(), tW2.String()}
	in.Instances[0], in.Instances[1] = in.Instances[1], in.Instances[0]
	in.Gateway[0], in.Gateway[1] = in.Gateway[1], in.Gateway[0]
	b := mustDesc(t, in)
	if !reflect.DeepEqual(a, b) {
		t.Fatalf("the same set gave another description:\n%+v\n%+v", a, b)
	}
}

func TestPathPeerLeavesTheSet(t *testing.T) {
	// node-1 calls i3 on node-3 too: two peers.
	in := tInput()
	in.Peers = append(in.Peers, nodeproto.Peer{Name: "node-3", PublicKey: tKey3, Endpoint: "192.0.2.3:51820", NodeAddress: tN3.String(), Instances: []string{tI3.String()}})
	in.Instances[0].Calls = []nodeproto.Call{{Workload: "db", Instance: ident.New(), Address: tI3.String(), Ports: tPort(5432)}}
	d := mustDesc(t, in)
	if len(d.Peers) != 2 || len(d.Instances) != 1 || len(d.Instances[0].Calls) != 1 {
		t.Fatalf("two peers and i1's call to i3: %+v", d)
	}
	// The next set has no node-3: its peer goes, and so does the call that crossed to it.
	in.Peers = in.Peers[:1]
	d = mustDesc(t, in)
	if len(d.Peers) != 1 || d.Peers[0].Name != "node-2" {
		t.Fatalf("node-3 left the set and is still a peer: %+v", d.Peers)
	}
	if len(d.Instances) != 1 || d.Instances[0].Calls != nil {
		t.Fatalf("the call to i3 on node-3, which has no peer now, is still across: %+v", d.Instances)
	}
	// Then no peer at all: the device stays, with none (Not settled 2, (a)), and nothing crosses.
	in.Peers = nil
	in.Keep = true
	d = mustDesc(t, in)
	if d == nil || len(d.Peers) != 0 || len(d.Instances) != 0 || len(d.NodeCalls) != 0 {
		t.Fatalf("with no peer and the device there: %+v", d)
	}
}

func TestPathNothingMadeWithNoPeer(t *testing.T) {
	in := tInput()
	in.Peers = nil
	d, notes, err := pathDescription(in)
	if d != nil || notes != nil || err != nil {
		t.Fatalf("a node sent no peer must make nothing: %+v %q %v", d, notes, err)
	}
}

func TestPathLeavesOutWhatItCannotApply(t *testing.T) {
	in := tInput()
	// i2 is still held here by an old generation's interface (decision 15); a peer has this
	// node's own key; a caller is named on the wrong node; a port is UDP.
	in.Held = []netip.Addr{tI2}
	in.Peers = append(in.Peers, nodeproto.Peer{Name: "self", PublicKey: tSelf, Endpoint: "192.0.2.9:51820", NodeAddress: tN3.String()})
	in.Instances[0].Callers = append(in.Instances[0].Callers,
		nodeproto.Caller{Address: tW2.String(), Node: "node-3", Ports: tPort(8080)},
		nodeproto.Caller{Address: tN2.String(), Node: "node-2", Ports: []nodeproto.Port{{Port: 53, Protocol: "udp"}}})
	d, notes, err := pathDescription(in)
	if err != nil {
		t.Fatalf("pathDescription: %v", err)
	}
	want := []string{"node-2 " + tKey2 + " 192.0.2.2:51820 " + tN2.String() + "/128," + tW2.String() + "/128"}
	if got := device(d); !reflect.DeepEqual(got, want) {
		t.Fatalf("the device:\n got  %q\n want %q", got, want)
	}
	if len(d.Instances) != 0 {
		t.Fatalf("i1 has no caller left that may arrive: %+v", d.Instances)
	}
	n := strings.Join(notes, "\n")
	for _, s := range []string{"held by an execution on this node", "this node's own public key", "is named on node node-3"} {
		if !strings.Contains(n, s) {
			t.Errorf("no note says %q:\n%s", s, n)
		}
	}
}

// The cut tunnel's log line (path.go): peer facts in, a verdict out, and one line a change.
func TestPathCutVerdict(t *testing.T) {
	t0 := time.Unix(1_800_000_000, 0)
	for _, c := range []struct {
		why   string
		f     pathPeerFacts
		now   time.Time
		cut   bool
		since time.Time
	}{
		{"in use, a handshake 100 s ago", pathPeerFacts{InUse: true, Handshake: t0, Added: t0}, t0.Add(100 * time.Second), false, time.Time{}},
		{"in use, a handshake 180 s ago, the bound itself", pathPeerFacts{InUse: true, Handshake: t0, Added: t0}, t0.Add(pathCutAfter), false, time.Time{}},
		{"in use, a handshake 181 s ago", pathPeerFacts{InUse: true, Handshake: t0, Added: t0}, t0.Add(181 * time.Second), true, t0},
		{"idle, a handshake an hour ago", pathPeerFacts{Handshake: t0, Added: t0}, t0.Add(time.Hour), false, time.Time{}},
		{"in use, none, added 30 s ago", pathPeerFacts{InUse: true, Added: t0}, t0.Add(pathNeverAfter), false, time.Time{}},
		{"in use, none, added 31 s ago", pathPeerFacts{InUse: true, Added: t0}, t0.Add(31 * time.Second), true, t0},
		{"idle, none, added an hour ago", pathPeerFacts{Added: t0}, t0.Add(time.Hour), false, time.Time{}},
	} {
		cut, since := pathPeerCut(c.f, c.now)
		if cut != c.cut || !since.Equal(c.since) {
			t.Errorf("%s: got cut %v since %v, want %v since %v", c.why, cut, since.UTC(), c.cut, c.since.UTC())
		}
	}
}

func TestPathCutLines(t *testing.T) {
	t0 := time.Unix(1_800_000_000, 0)
	// node-1 as tInput has it, in use with node-2 (i2 calls i1; the gateway sends to w2), and a
	// peer node-3 that nothing here calls or is called by.
	in := tInput()
	in.Peers = append(in.Peers, nodeproto.Peer{Name: "node-3", PublicKey: tKey3, Endpoint: "192.0.2.3:51820", NodeAddress: tN3.String()})
	d := mustDesc(t, in)
	added := map[string]time.Time{tKey2: t0.Add(-10 * time.Second), tKey3: t0.Add(-10 * time.Second)}
	facts := pathPeersOf(d, pathParseHandshakes(tKey2+"\t1800000000\n"+tKey3+"\t1800000000\n"), added)
	if len(facts) != 2 || !facts[0].InUse || facts[1].InUse || !facts[0].Handshake.Equal(t0) {
		t.Fatalf("the facts: node-2 in use with its handshake at t0, node-3 idle: %+v", facts)
	}
	look := func(was map[string]pathCut, facts []pathPeerFacts, now time.Duration) ([]string, map[string]pathCut) {
		return pathCutLines(was, facts, t0.Add(now))
	}
	one := func(step string, lines []string, want string) {
		t.Helper()
		if len(lines) != 1 || !strings.Contains(lines[0], want) {
			t.Fatalf("%s: want one line with %q, got %q", step, want, lines)
		}
	}
	lines, cut := look(nil, facts, 100*time.Second)
	if len(lines) != 0 || len(cut) != 0 {
		t.Fatalf("at 100 s: %q %v", lines, cut)
	}
	// Past the bound: one line for node-2, which is in use, and none for node-3, which is not.
	lines, cut = look(cut, facts, 181*time.Second)
	one("at 181 s", lines, "path: peer node-2 has had no handshake since 2027-01-15T08:00:00Z (181 s, past the bound of 180 s): every call across between this node and node node-2 fails")
	// The age is rounded up, so it always reads past the bound: 180.4 s is 181 s, not 180 s.
	if l, _ := look(nil, facts, 180*time.Second+400*time.Millisecond); len(l) != 1 || !strings.Contains(l[0], "(181 s, past the bound of 180 s)") {
		t.Fatalf("at 180.4 s: %q", l)
	}
	// Once a change, not once a look.
	if lines, cut = look(cut, facts, 186*time.Second); len(lines) != 0 || cut[tKey2].Name != "node-2" {
		t.Fatalf("at 186 s, still cut: %q %v", lines, cut)
	}
	// The handshake returns.
	back := pathPeersOf(d, pathParseHandshakes(tKey2+"\t1800000190\n"+tKey3+"\t1800000000\n"), added)
	lines, cut = look(cut, back, 192*time.Second)
	one("at 192 s", lines, "path: peer node-2 has a handshake again at 2027-01-15T08:03:10Z, after none since 2027-01-15T08:00:00Z: calls across between this node and node node-2 pass again")
	if len(cut) != 0 {
		t.Fatalf("after the handshake, still cut: %v", cut)
	}
	// A peer that never answered, counted from when it was added.
	never := pathPeersOf(d, pathParseHandshakes(tKey2+"\t0\n"+tKey3+"\t0\n"), added)
	if lines, _ = look(nil, never, 20*time.Second); len(lines) != 0 {
		t.Fatalf("30 s after it was added, the bound itself: %q", lines)
	}
	if l, _ := look(nil, never, 20*time.Second+time.Millisecond); len(l) != 1 || !strings.Contains(l[0], "(31 s, past the bound of 30 s)") {
		t.Fatalf("30.001 s after it was added: %q", l)
	}
	lines, cut = look(nil, never, 21*time.Second)
	one("31 s after it was added", lines, "path: peer node-2 has had no handshake since it was added at 2027-01-15T07:59:50Z (31 s, past the bound of 30 s)")
	// A cut peer that leaves the device is said once more, and then not at all.
	lines, cut = look(cut, nil, 40*time.Second)
	one("gone", lines, "path: peer node-2 is no longer reported")
	if len(cut) != 0 {
		t.Fatalf("a peer gone is still cut: %v", cut)
	}
}
