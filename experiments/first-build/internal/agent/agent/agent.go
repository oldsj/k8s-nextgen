//go:build linux

// Package agent is the node agent (plans/stage4.md, "The agent"): the session with the control
// plane, reconcile of the assignment set, reports, and adoption at start. Each execution runs
// under its own supervisor (package sandbox); the agent observes and can die at any time.
package agent

import (
	"context"
	"crypto/ecdsa"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/rand/v2"
	"net/netip"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/agent/image"
	"github.com/oldsj/k8s-nextgen/internal/agent/netns"
	"github.com/oldsj/k8s-nextgen/internal/agent/sandbox"
	"github.com/oldsj/k8s-nextgen/internal/agent/state"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/timing"
)

// Exit codes of Run.
const (
	ExitOK      = 0
	ExitError   = 1
	ExitStopped = 3 // S0102 or S0110: every instance stopped
	ExitMachine = 4 // the state directory was made on another machine
)

// Options are the agent's flags.
type Options struct {
	Server, Node, Token string
	Pins                []string // the cluster's authority pins (--authority), for https://
	Dir, ImageCache     string
	Runsc               string       // absolute path
	IPv4Pool            netip.Prefix // node-local IPv4
	Prefix              netip.Prefix // used only when the welcome names none
	Release             int
	Version             string // the hello's agent string
	RootfsWrites        int64  // bytes an instance may write to its root filesystem (runsc --overlay2 size)
	BootIDFile          string // test hook: read the boot ID here instead of the kernel's
	VolumeGroup         string // the LVM volume group for Pinned volumes; "" for none
	// AdoptVolumes is the names ("home/db") whose labelled logical volume, from an earlier
	// store, the agent may adopt when told to make the volume new (--adopt-volume;
	// plans/recoverable.md, A1). Without a name here a candidate is reported, never adopted.
	AdoptVolumes    []string
	GatewayUser     string // the gateway's user, for its socket and its output rule; "" for no gateway
	PathPort        int    // the path's UDP port (--path-port; plans/release-12.md, decision 7); 0: 51820
	GatewayTestCert string // test hook: a certificate chain (PEM) the gateway serves
	GatewayTestKey  string // test hook: its key (PEM)
	DieAfterReady   string // test hook: exit after the first report showing this workload ready
	MachineID       string // test hook
	Out             io.Writer
}

// Agent is one agent process on its state directory.
type Agent struct {
	o     Options
	d     *state.Dir
	rs    sandbox.Runsc
	cache image.Cache
	key   *ecdsa.PrivateKey
	inc   ident.ID
	run   ident.ID
	t     timing.Settings
	logw  *os.File

	mu    sync.Mutex
	execs map[ident.ID]*exe // each instance's current execution
	// next is an instance's next generation while it prepares beside the current one, which
	// still runs (exe.pending; plans/one-application.md, decision 9). The reports show it in
	// place of the current one; the gateway, the rules and the volumes go on with the current one.
	next     map[ident.ID]*exe
	old      []*exe          // earlier generations still stopping; not in the inventory
	finished map[string]bool // execution IDs that never start again
	prefix   netip.Prefix
	node     netip.Addr
	welcomed bool
	proto    int       // the protocol version of the session last welcomed
	adopt    *adoption // what adoption found, acted on at the first welcome
	bootID   string    // this boot's ID
	vols     *vols     // the node's volumes
	bk       *backups  // the node's backup runs (backup.go)
	gw       *gwState  // the gateway's socket; nil with no gateway user
	out      *outside  // the resolver and its answers (outside.go)
	files    *fetcher  // the node's copy of declared files' contents, and their fetches (files.go)
	path     pathState // the node's half of the path between nodes (pathnode.go)
	// gwReports is each gateway of the last Assign, served or refused (Report.gateways).
	gwReports []nodeproto.GatewayReport
	newBoot   bool // the state was written in another boot: nothing is taken back
	changed   chan struct{}
	runtime   string
	attempt   int

	rulesc    chan struct{}
	rulesMu   sync.Mutex
	rulesText string
	rulesOff  bool // set when the agent stops everything: no rebuild after the table is removed

	outputs atomic.Int32 // output requests being answered (output.go)

	cpuWarned atomic.Bool // the tenants' CPU share was found not held (exe.go, cpuCheck)

	// dialErr is the last connection failure logged: each distinct one is logged once, so an
	// unknown token (401) says so in the agent's log, and a server that is down does not
	// fill it (the restore drill, plans/home-trial.md).
	dialErr string
}

// Run is the agent's main: it returns the process's exit code.
func Run(o Options) int {
	if o.Out == nil {
		o.Out = os.Stdout
	}
	d, err := state.Open(o.Dir, o.MachineID)
	if err != nil {
		if errors.Is(err, state.ErrOtherMachine) {
			fmt.Fprintln(os.Stderr, "nextgen agent: refusing to run:", err)
			return ExitMachine
		}
		fmt.Fprintln(os.Stderr, "nextgen agent:", err)
		return ExitError
	}
	defer d.Close()
	ag := &Agent{o: o, d: d, rs: sandbox.Runsc{Path: o.Runsc, Root: sandbox.Root},
		cache: image.Cache{Dir: o.ImageCache}, run: ident.New(), t: timing.Real(),
		execs: map[ident.ID]*exe{}, next: map[ident.ID]*exe{}, finished: map[string]bool{}, changed: make(chan struct{}, 1), rulesc: make(chan struct{}, 1),
		prefix: o.Prefix, out: newOutside()}
	ag.files = newFetcher(ag)
	if ag.cache.Dir == "" {
		ag.cache.Dir = filepath.Join(o.Dir, "images")
	}
	if ag.logw, err = os.OpenFile(filepath.Join(o.Dir, "log"), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600); err != nil {
		fmt.Fprintln(os.Stderr, "nextgen agent:", err)
		return ExitError
	}
	// The image cache says in the agent's log when it pulls an image again (image.Cache.Logf).
	ag.cache.Logf = ag.logf
	if err := ag.identity(); err != nil {
		fmt.Fprintln(os.Stderr, "nextgen agent:", err)
		return ExitError
	}
	ag.pathKeyInit() // path.key, made whether or not this machine has WireGuard (decision 6)
	ag.runtime = "runsc " + ag.rs.Version()
	if err := ag.bootCheck(); err != nil {
		fmt.Fprintln(os.Stderr, "nextgen agent:", err)
		return ExitError
	}
	ag.vols = newVols(ag)
	ag.vols.scan()
	// Before the first report: a backup run cut by a kill is reported failed (backup.go).
	ag.backupStart()
	ag.adoptRead() // reads only: the machine changes after a welcome
	if err := ag.gatewayStart(); err != nil {
		fmt.Fprintln(os.Stderr, "nextgen agent:", err)
		return ExitError
	}
	for {
		wait, code, done := ag.connect()
		if done {
			return code
		}
		time.Sleep(wait)
	}
}

// logf writes one event line to DIR/log and to the agent's output.
func (ag *Agent) logf(format string, args ...any) {
	line := fmt.Sprintf(format, args...) + "\n"
	ag.logw.WriteString(line)
	io.WriteString(ag.o.Out, line)
}

// identity loads the node key and the incarnation, or makes them on first use.
func (ag *Agent) identity() error {
	kp := filepath.Join(ag.o.Dir, "key")
	b, err := os.ReadFile(kp)
	switch {
	case err == nil:
		if ag.key, err = nodeproto.ParsePrivate(b); err != nil {
			return fmt.Errorf("%s: %v", kp, err)
		}
	case errors.Is(err, os.ErrNotExist):
		if ag.key, err = nodeproto.NewKey(); err != nil {
			return err
		}
		if b, err = nodeproto.MarshalPrivate(ag.key); err != nil {
			return err
		}
		if err := state.WriteFile(kp, b, 0o600); err != nil {
			return err
		}
	default:
		return err
	}
	ip := filepath.Join(ag.o.Dir, "incarnation")
	b, err = os.ReadFile(ip)
	switch {
	case err == nil:
		ag.inc, err = ident.Parse(strings.TrimSpace(string(b)))
		return err
	case errors.Is(err, os.ErrNotExist):
		ag.inc = ident.New()
		return state.WriteFile(ip, []byte(ag.inc.String()+"\n"), 0o600)
	}
	return err
}

// stopEverything follows a refusal with stop_all (S0102, S0110): every execution stops, and
// the machine is left with none of this stage's names. After S0110 the node was removed: the
// key and the incarnation are deleted, so the next start joins as a new node with a new key.
func (ag *Agent) stopEverything(code string) int {
	n := ag.stopAll()
	removeOrphans(ag.rs, map[string]bool{}, map[string]bool{}, nil)
	ag.rulesMu.Lock()
	ag.rulesOff = true
	unforward4() // before the table goes: its guard is what keeps other traffic from passing
	unforward6()
	ag.pathRemove(code) // the device first, then the path's table, then the agent's (N0-i)
	netns.RemoveTable()
	ag.rulesMu.Unlock()
	if code == "S0110" {
		os.Remove(filepath.Join(ag.o.Dir, "key"))
		os.Remove(filepath.Join(ag.o.Dir, "incarnation"))
		os.RemoveAll(filepath.Join(ag.o.Dir, contentsDir)) // the contents the removed node was given
	}
	ag.logf("stopped %d instances", n)
	return ExitStopped
}

// connect opens one session and runs it until the connection ends. It returns how long to wait
// before the next attempt, or done with the process's exit code.
func (ag *Agent) connect() (time.Duration, int, bool) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	c, err := nodeproto.Dial(ctx, ag.o.Server, ag.o.Token, nodeproto.DialOptions{Pins: ag.o.Pins})
	cancel()
	if err != nil {
		if errors.Is(err, nodeproto.ErrUntrusted) {
			// Every one is logged: a control plane that is not the pinned one is worth seeing
			// each time. Nothing else happens: no hello is sent, so nothing it could say (S0110
			// included) reaches the agent, and the key and the incarnation stay as they are.
			ag.dialErr = ""
			ag.logf("untrusted control plane at %s: %v; retrying", ag.o.Server, err)
			return ag.jitter(), 0, false
		}
		if m := err.Error(); m != ag.dialErr {
			ag.dialErr = m
			ag.logf("cannot reach the control plane at %s: %v; retrying", ag.o.Server, err)
		}
		return ag.jitter(), 0, false
	}
	ag.dialErr = ""
	defer c.Close()
	pmax, schema := nodeproto.ProtocolMax, nodeproto.SchemaHash()
	if p, s, ok := testProtocolMax(); ok {
		pmax, schema = p, s
	}
	hello := nodeproto.Hello{Node: ag.o.Node, Incarnation: ag.inc, Agent: ag.o.Version, Capability: nodeproto.CapabilitySignIn,
		Schema: schema, Inventory: ag.reportInventory(),
		ProtocolMin: nodeproto.ProtocolMin, ProtocolMax: pmax, Release: ag.o.Release,
		Run: ag.run, Classes: []string{"sandbox"}, Runtime: ag.runtime}
	// The boot (version 5): a new one tells the server the node restarted, so it counts the
	// missing executions as lost at a restart, with no failure. A boot ID that does not parse
	// is sent as zero, which the server ignores.
	hello.Boot, _ = ident.Parse(ag.bootID)
	ag.pathHello(&hello, pmax) // the mesh key and endpoint, at 16, when this machine can make the path
	if err := nodeproto.Prove(ag.key, c.Nonce(), c.Binding(), &hello); err != nil {
		ag.logf("proof: %v", err)
		return ag.jitter(), 0, false
	}
	if err := c.Send(nodeproto.Msg{Hello: &hello}); err != nil {
		return ag.jitter(), 0, false
	}
	c.SetReadDeadline(time.Now().Add(5 * time.Second))
	m, err := c.Recv()
	switch {
	case err != nil:
		return ag.jitter(), 0, false
	case m.Refused != nil:
		r := m.Refused
		ag.logf("refused %s %s", r.Code, r.Message)
		if r.StopAll {
			return 0, ag.stopEverything(r.Code), true
		}
		if r.RetryAfterMs > 0 {
			return time.Duration(r.RetryAfterMs)*time.Millisecond + 20*time.Millisecond, 0, false
		}
		return ag.jitter(), 0, false
	case m.Welcome == nil:
		ag.logf("the control plane sent %s before the welcome", m.Kind())
		return ag.jitter(), 0, false
	}
	w := m.Welcome
	if ag.o.Release > w.ClusterVersion+1 {
		ag.logf("takes no work: release %d is above the cluster version %d plus one", ag.o.Release, w.ClusterVersion)
		return ag.t.ReconnectCap, 0, false
	}
	ag.logf("welcomed %s, protocol %d", w.Session, w.Protocol)
	ag.attempt = 0
	if w.ReconnectMs > 0 && w.ReconnectCapMs > 0 {
		ag.t.ReconnectBase = time.Duration(w.ReconnectMs) * time.Millisecond
		ag.t.ReconnectCap = time.Duration(w.ReconnectCapMs) * time.Millisecond
	}
	if w.SilenceMs > 0 {
		ag.t.Silence = time.Duration(w.SilenceMs) * time.Millisecond
	}
	if err := ag.welcome(w); err != nil {
		ag.logf("node setup: %v", err)
	}
	if code, done := ag.session(c, w.Session); done {
		return 0, code, true
	}
	return ag.jitter(), 0, false
}

// testProtocolMax is a test hook (plans/two-tenants.md, N2.3): with NEXTGEN_TEST_HOOKS=1 and
// NEXTGEN_TEST_PROTOCOL_MAX=P, a version this release still speaks below its newest, the agent
// offers versions up to P only and names P's pinned schema, as `fake run --protocol` does, so
// its session speaks P and it is sent nothing newer.
func testProtocolMax() (int, string, bool) {
	if os.Getenv("NEXTGEN_TEST_HOOKS") != "1" {
		return 0, "", false
	}
	p, err := strconv.Atoi(os.Getenv("NEXTGEN_TEST_PROTOCOL_MAX"))
	if err != nil || p < nodeproto.ProtocolMin || p >= nodeproto.ProtocolMax {
		return 0, "", false
	}
	s, ok := nodeproto.Pinned[p]
	return p, s, ok
}

func (ag *Agent) jitter() time.Duration {
	d := ag.t.ReconnectBase << min(ag.attempt, 20)
	if d <= 0 || d > ag.t.ReconnectCap {
		d = ag.t.ReconnectCap
	}
	ag.attempt++
	return time.Duration(rand.Int64N(int64(d) + 1))
}

// welcome takes the welcome's addresses and, at the process's first welcome, acts on what
// adoption found: the machine changes only now.
func (ag *Agent) welcome(w *nodeproto.Welcome) error {
	ag.mu.Lock()
	first := !ag.welcomed
	ag.welcomed = true
	ag.proto = w.Protocol
	if p, err := netip.ParsePrefix(w.Prefix); err == nil && p.Addr().Is6() {
		ag.prefix = p.Masked()
	} else if first {
		ag.logf("the welcome names no prefix; using %s", ag.prefix)
	}
	if a, err := netip.ParseAddr(w.NodeAddress); err == nil {
		ag.node = a
	} else {
		ag.node = netns.Addr(ag.prefix, 0, ag.o.Node)
	}
	node := ag.node
	ag.mu.Unlock()
	err := hostSetup(node)
	if err == nil {
		err = ag.forward6()
	}
	if err == nil {
		err = ag.forward4()
	}
	if first {
		go ag.rulesLoop()
		go ag.vols.loop()
		if err := ag.resolverStart(); err != nil {
			ag.logf("resolver: %v", err)
		}
		ag.afterWelcome()
	}
	return err
}

// session runs one open session: an Assign is applied, a Ping is answered with a report, and
// a report goes out whenever the inventory changes, at most one per 50 ms.
func (ag *Agent) session(c *nodeproto.Conn, sess nodeproto.SessionNo) (int, bool) {
	frames := make(chan nodeproto.Msg, 16)
	errc := make(chan error, 1)
	silence := ag.t.Silence
	quit := make(chan struct{})
	defer close(quit)
	// Declared files by digest (files.go): requests go on this session only, after its first set.
	ag.files.begin(c)
	defer ag.files.end(c)
	// lastFrame and the slowest step of this loop go into the "connection lost" line, to tell a
	// silent control plane from an agent that stopped reading.
	var lastFrame atomic.Int64
	lastFrame.Store(time.Now().UnixNano())
	var slowest time.Duration
	slowName := ""
	go func() {
		for {
			c.SetReadDeadline(time.Now().Add(silence))
			m, err := c.Recv()
			if err != nil {
				errc <- err
				return
			}
			lastFrame.Store(time.Now().UnixNano())
			select {
			case frames <- m:
			case <-quit:
				return
			}
		}
	}()
	timed := func(name string, t0 time.Time) {
		if d := time.Since(t0); d > slowest {
			slowest, slowName = d, name
		}
	}
	var echo, version, seq uint64
	last := map[ident.ID]string{}
	lastVols, lastGws, lastBk := "", "", ""
	report := func() bool {
		defer timed("report", time.Now())
		inv := ag.reportInventory()
		seq++
		vr := ag.volReports()
		gr := ag.gatewayReports()
		br := ag.backupReports()
		r := nodeproto.Report{Session: sess, Seq: seq, Echo: echo, AssignVersion: version, Executions: inv, Volumes: vr, Gateways: gr, Backups: br}
		if err := c.Send(nodeproto.Msg{Report: &r}); err != nil {
			return false
		}
		last, lastVols, lastGws, lastBk = signatures(inv), volSig(vr), fmt.Sprint(gr), backupSig(br)
		ag.sent(inv)
		ag.backupSent(br)
		return true
	}
	if !report() {
		return 0, false
	}
	tick := time.NewTicker(50 * time.Millisecond)
	defer tick.Stop()
	for {
		select {
		case err := <-errc:
			ag.logf("connection lost: %v (last frame %d ms ago; slowest step of the session loop %d ms, %s; %d frames queued)",
				err, time.Since(time.Unix(0, lastFrame.Load())).Milliseconds(), slowest.Milliseconds(), slowName, len(frames))
			return 0, false
		case m := <-frames:
			switch {
			case m.Assign != nil:
				t0 := time.Now()
				vols := m.Assign.Volumes
				ag.vols.set(vols) // before the instances: their starts read it
				ag.backupAssign(vols)
				ag.assign(m.Assign.Instances)
				ag.files.assign(c, m.Assign.Instances)
				ag.gatewaySet(m.Assign)
				ag.pathTake(m.Assign.Peers)
				ag.rulesLater()
				timed("assign", t0)
				version = m.Assign.Version
				if !ag.files.ask(c) || !report() {
					return 0, false
				}
			case m.Ping != nil:
				echo = m.Ping.Tick
				if !report() {
					return 0, false
				}
			case m.Refused != nil:
				r := m.Refused
				ag.logf("refused %s %s", r.Code, r.Message)
				if r.StopAll {
					return ag.stopEverything(r.Code), true
				}
				return 0, false
			case m.Ack != nil:
				for _, x := range m.Ack.Refused {
					ag.logf("report %d: %s %s", m.Ack.Seq, x.Code, x.Message)
				}
			case m.OutputRequest != nil:
				ag.output(c, m.OutputRequest) // answered on its own goroutine
			case m.FileContent != nil:
				ag.files.answer(m.FileContent)
			}
		case <-ag.files.kick:
			if !ag.files.ask(c) {
				return 0, false
			}
		case <-ag.changed:
		case <-tick.C:
			// A change is a change of state, readiness, exit, ports or kills; times are not.
			if (!sameSigs(last, signatures(ag.reportInventory())) || volSig(ag.volReports()) != lastVols || fmt.Sprint(ag.gatewayReports()) != lastGws ||
				backupSig(ag.backupReports()) != lastBk) && !report() {
				return 0, false
			}
		}
	}
}

func signatures(inv []nodeproto.Execution) map[ident.ID]string {
	out := map[ident.ID]string{}
	for _, e := range inv {
		x := e
		x.UpMs, x.ReadyForMs, x.MaxReadyForMs, x.Output, x.SinceOOMMs, x.MemoryPeak = 0, 0, 0, nil, 0, 0
		b, _ := json.Marshal(x)
		out[e.Instance] = string(b)
	}
	return out
}

func volSig(vr []nodeproto.VolumeReport) string {
	b, _ := json.Marshal(vr)
	return string(b)
}

// volReports is every volume the node holds; "attached" when a running instance has it.
func (ag *Agent) volReports() []nodeproto.VolumeReport {
	ag.mu.Lock()
	attached := map[ident.ID]bool{}
	for _, x := range ag.execs {
		if x.state == "running" {
			for _, v := range x.a.Volumes {
				attached[v.Volume] = true
			}
		}
	}
	ag.mu.Unlock()
	return ag.vols.reports(attached)
}

func sameSigs(a, b map[ident.ID]string) bool {
	if len(a) != len(b) {
		return false
	}
	for k, v := range a {
		if b[k] != v {
			return false
		}
	}
	return true
}

// poke tells the session something changed.
func (ag *Agent) poke() {
	select {
	case ag.changed <- struct{}{}:
	default:
	}
}

// inventory is every execution the agent holds, in instance-name order: what runs, for the
// gateway's readiness.
func (ag *Agent) inventory() []nodeproto.Execution { return ag.executions(false) }

// reportInventory is the inventory the control plane is sent: an instance whose next generation
// prepares beside the current one is shown at that generation, as it was when the current one
// stopped first (decision 9). One execution for each instance, as the protocol has it.
func (ag *Agent) reportInventory() []nodeproto.Execution { return ag.executions(true) }

func (ag *Agent) executions(next bool) []nodeproto.Execution {
	ag.mu.Lock()
	defer ag.mu.Unlock()
	xs := make([]*exe, 0, len(ag.execs))
	for inst, x := range ag.execs {
		if n := ag.next[inst]; next && n != nil {
			x = n
		}
		xs = append(xs, x)
	}
	sort.Slice(xs, func(i, j int) bool { return xs[i].a.Name < xs[j].a.Name })
	out := make([]nodeproto.Execution, 0, len(xs))
	now := state.BootNanos()
	for _, x := range xs {
		out = append(out, x.execution(now))
	}
	return out
}

// sent records that a report carrying inv went out: a stopped execution has now been shown,
// and the die-after-ready hook fires on the first report showing its workload ready.
func (ag *Agent) sent(inv []nodeproto.Execution) {
	ag.mu.Lock()
	defer ag.mu.Unlock()
	for _, e := range inv {
		x := ag.execs[e.Instance]
		if n := ag.next[e.Instance]; n != nil && n.a.Generation == e.Generation {
			x = n
		}
		if x == nil || x.a.Generation != e.Generation {
			continue
		}
		if x.ended {
			x.endSent = true
		}
		if ag.o.DieAfterReady != "" && e.Ready && x.a.WorkloadName == ag.o.DieAfterReady {
			ag.logw.WriteString("die-after-ready " + ag.o.DieAfterReady + ": exiting with no cleanup\n")
			os.Exit(ExitError)
		}
	}
}

// assign applies the whole assignment set. An instance new to the node, or at a new
// generation, starts a new execution; the new generation starts once the old one is gone. A
// new generation of an instance whose execution runs prepares first, beside it: its image is
// pulled and unpacked before the running one is asked to stop (exe.pending, handover.go). A
// held instance missing from the set is stopped; once a report has shown it stopped, the next
// set drops it.
func (ag *Agent) assign(set []nodeproto.Assignment) {
	ag.mu.Lock()
	defer ag.mu.Unlock()
	want := map[ident.ID]nodeproto.Assignment{}
	for _, a := range set {
		want[a.Instance] = a
	}
	for inst, x := range ag.execs {
		a, ok := want[inst]
		n := ag.next[inst]
		switch {
		case !ok && x.ended && x.endSent:
			delete(ag.execs, inst)
		case !ok && n != nil:
			// Left out while its next generation prepares: both stop, and the next becomes the
			// current one, so the report that shows the instance stopped comes only once the
			// running one has ended too.
			x.requestStop()
			n.requestStop()
			ag.old = append(ag.old, x)
			ag.execs[inst] = n
			delete(ag.next, inst)
		case !ok:
			x.requestStop()
		case n != nil && a.Generation == n.a.Generation:
			// Still preparing: the live fields go to both, since the running one carries the
			// instance's address until the next one takes over.
			changed := !reflect.DeepEqual(x.a.Calls, a.Calls)
			n.a.ReadyWithinMs, n.a.Calls, n.a.Outside, n.a.Callers = a.ReadyWithinMs, a.Calls, a.Outside, a.Callers
			x.a.Calls, x.a.Outside, x.a.Callers = a.Calls, a.Outside, a.Callers
			if changed {
				x.rewriteHosts()
			}
			delete(want, inst)
		case a.Generation != x.a.Generation:
			if n != nil { // a generation newer than the one preparing: that one stops
				n.requestStop()
				ag.old = append(ag.old, n)
				delete(ag.next, inst)
			}
			if x.running() && !x.stopOn && !ag.finished[ExecID(inst, a.Generation)] {
				p := ag.newExe(a, nil)
				p.pending = true
				ag.next[inst] = p
				go p.run()
				delete(want, inst)
				continue
			}
			x.requestStop()
			ag.old = append(ag.old, x)
			delete(ag.execs, inst)
		default:
			changed := !reflect.DeepEqual(x.a.Calls, a.Calls)
			x.a.ReadyWithinMs, x.a.Calls, x.a.Outside = a.ReadyWithinMs, a.Calls, a.Outside // live fields
			// The path's (pathnode.go), read at the rules' rebuild.
			x.a.Callers = a.Callers
			if changed {
				x.rewriteHosts() // the rules follow from the rebuild after every assignment
			}
			delete(want, inst)
		}
	}
	for _, a := range set {
		if _, ok := want[a.Instance]; !ok {
			continue
		}
		if _, held := ag.execs[a.Instance]; held {
			continue
		}
		id := ExecID(a.Instance, a.Generation)
		if ag.finished[id] {
			continue // an execution starts at most once
		}
		var after []<-chan struct{}
		for _, o := range ag.old {
			if o.a.Instance == a.Instance && !o.gone() {
				after = append(after, o.done)
			}
		}
		x := ag.newExe(a, after)
		ag.execs[a.Instance] = x
		go x.run()
	}
	// Forget earlier generations that are gone.
	keep := ag.old[:0]
	for _, o := range ag.old {
		select {
		case <-o.done:
		default:
			keep = append(keep, o)
		}
	}
	ag.old = keep
}

// stopAll stops every execution and waits for them, and returns how many were running.
func (ag *Agent) stopAll() int {
	ag.mu.Lock()
	var all []*exe
	n := 0
	for _, x := range ag.execs {
		if x.running() {
			n++
		}
		if ag.welcomed {
			x.requestStop()
		}
		all = append(all, x)
	}
	for _, x := range ag.next {
		if ag.welcomed {
			x.requestStop()
		}
		all = append(all, x)
	}
	all = append(all, ag.old...)
	welcomed := ag.welcomed
	ag.mu.Unlock()
	if !welcomed {
		// Nothing was taken over by this process: stop what adoption found directly.
		for _, x := range all {
			x.stopDirect()
		}
		return n
	}
	deadline := time.After(30 * time.Second)
	for _, x := range all {
		select {
		case <-x.done:
		case <-deadline:
			return n
		}
	}
	return n
}

// ExecID is an execution's runsc ID: the instance's identity, then the generation padded to
// ten digits, so no ID is a prefix of another.
func ExecID(inst ident.ID, gen int64) string {
	return state.ExecID(inst.String(), uint64(gen))
}
