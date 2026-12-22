package main

import (
	"context"
	"crypto/ecdh"
	crand "crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"math/rand/v2"
	"os"
	"slices"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/fakenode"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/release"
	"github.com/oldsj/k8s-nextgen/internal/timing"
)

// fakeAgent is the Hello's agent string.
const fakeAgent = "fake/stage2"

// exitReplaced is fake run's exit code after S0102 or S0110.
const exitReplaced = 3

// fakeRun is the fake node as an agent: it opens sessions with the control plane, runs what
// each Assign says in the simulation, and reports. It logs one line per event to stdout:
// `refused <code> <message>`, `welcomed <session>`, and on S0102 `replaced by another agent;
// stopped N instances`, after which it exits 3. It reconnects with full jitter, or after the
// time a refusal names.
func fakeRun(args []string) int {
	fs := flag.NewFlagSet("fake run", flag.ContinueOnError)
	server := fs.String("server", "", "the control plane's URL")
	pin := authorityFlag(fs)
	name := fs.String("node", "", "the node's name")
	token := fs.String("token", "", "the node's bearer token")
	dir := fs.String("dir", "", "the fake node's state directory")
	script := fs.String("script", "", "workload=behaviour,...")
	scale := fs.Int("time-scale", 1, "divide the built-in times by N")
	// Hidden: the protocol versions the Hello offers, MIN-MAX, for testing the handshake.
	proto := fs.String("protocol", fmt.Sprintf("%d-%d", nodeproto.ProtocolMin, nodeproto.ProtocolMax), "")
	rel := fs.Int("release", release.Version, "") // hidden: the release the Hello names
	reboot := fs.Bool("reboot", false, "pretend the node's machine restarted: a new boot, and no executions kept")
	// Hidden: the capability the Hello carries. The fake node serves nothing, so it says it
	// enforces sign-in; 1 is an agent from before sign-in, which is sent no signed-in route.
	capability := fs.Int("capability", nodeproto.CapabilitySignIn, "")
	// Hidden, and refused without NEXTGEN_TEST_HOOKS=1: a file that receives the sign-ins as
	// sent, values included, so a test can search the store and the logs for them and compare
	// what two nodes were sent. The test keeps the file outside what it searches, and removes it.
	signInsOut := fs.String("test-sign-ins-out", "", "")
	// Hidden, and refused without NEXTGEN_TEST_HOOKS=1: a file that receives the gateways and
	// certificates as sent, each certificate's private key included, so a test can serve them
	// with the gateway's snapshot hook (scripts/first-cert.sh). It writes a key to disk: it is
	// the fake node's alone, and nothing that ships may carry such a hook.
	gatewaysOut := fs.String("test-gateways-out", "", "")
	// Hidden, and refused without NEXTGEN_TEST_HOOKS=1: a digest the fake node asks for once,
	// after the first set at protocol 15 that sends a file by digest, naming the first instance
	// with such a file, whether or not its set carries that digest; it prints the answer
	// (plans/release-11.md, F2: a node is given only content its own instances use).
	testAsk := fs.String("test-ask", "", "")
	// Hidden, and refused without NEXTGEN_TEST_HOOKS=1: a file that receives every frame the
	// control plane sends, as it came, one JSON payload per line, so a test can compare what two
	// releases sent a node held to one version, byte for byte (plans/release-12.md, S0). Secret
	// values and file contents are in it: the test keeps it outside what it searches, and
	// removes it.
	framesOut := fs.String("test-frames", "", "")
	// The path between nodes (plans/release-12.md, decision 17). From protocol 16 the fake
	// node publishes a WireGuard public key made for this run, and the endpoint given here; a
	// fake node dials loopback, so it states its address. --no-path publishes neither: an agent
	// that found no WireGuard.
	endpoint := fs.String("endpoint", "127.0.0.1:51820", "the endpoint the Hello publishes for the path between nodes, ADDR:PORT or :PORT")
	noPath := fs.Bool("no-path", false, "publish no key and no endpoint for the path between nodes")
	var pmin, pmax int
	if fs.Parse(args) != nil || fs.NArg() > 0 || *server == "" || *name == "" || *token == "" || *dir == "" {
		fmt.Fprintln(os.Stderr, "usage: nextgen "+fakeUsage)
		return exitError
	}
	if n, err := fmt.Sscanf(*proto, "%d-%d", &pmin, &pmax); n != 2 || err != nil || pmin < 1 || pmax < pmin {
		fmt.Fprintln(os.Stderr, "nextgen fake run: --protocol is MIN-MAX, such as 1-1")
		return exitError
	}
	pins, err := dialPins(*pin)
	if err == nil {
		err = nodeproto.CheckServer(*server, pins)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen fake run:", err) // refuses to start (plans/node-link.md, N0 and N2)
		return exitError
	}
	sc, err := fakenode.ParseScript(*script)
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen fake run:", err)
		return exitError
	}
	t := timing.Real().Scaled(*scale)
	n, err := fakenode.Open(*dir, sc, fakenode.TimesOf(t))
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen fake run:", err)
		return exitError
	}
	defer n.Close()
	if *reboot {
		if err := n.Reboot(); err != nil {
			fmt.Fprintln(os.Stderr, "nextgen fake run:", err)
			return exitError
		}
		fmt.Printf("rebooted: boot %s\n", n.Boot)
	}
	logf := func(format string, args ...any) { fmt.Printf(format+"\n", args...) }
	a := &agent{n: n, name: *name, pins: pins, logf: logf, silence: t.Silence, base: t.ReconnectBase, cap: t.ReconnectCap, pmin: pmin, pmax: pmax, release: *rel, capability: *capability, held: map[string][]byte{}}
	if pmax >= nodeproto.PathSince && !*noPath {
		k, err := ecdh.X25519().GenerateKey(crand.Reader)
		if err != nil {
			fmt.Fprintln(os.Stderr, "nextgen fake run:", err)
			return exitError
		}
		a.meshKey, a.meshEndpoint = base64.StdEncoding.EncodeToString(k.PublicKey().Bytes()), *endpoint
		fmt.Printf("path key %s, endpoint %s\n", a.meshKey, a.meshEndpoint)
	}
	if *signInsOut != "" {
		if os.Getenv("NEXTGEN_TEST_HOOKS") != "1" {
			fmt.Fprintln(os.Stderr, "nextgen fake run: --test-sign-ins-out is a test hook; it needs NEXTGEN_TEST_HOOKS=1")
			return exitError
		}
		a.signInsOut = *signInsOut
	}
	if *gatewaysOut != "" {
		if os.Getenv("NEXTGEN_TEST_HOOKS") != "1" {
			fmt.Fprintln(os.Stderr, "nextgen fake run: --test-gateways-out is a test hook; it needs NEXTGEN_TEST_HOOKS=1")
			return exitError
		}
		a.gatewaysOut = *gatewaysOut
	}
	if *testAsk != "" {
		if os.Getenv("NEXTGEN_TEST_HOOKS") != "1" {
			fmt.Fprintln(os.Stderr, "nextgen fake run: --test-ask is a test hook; it needs NEXTGEN_TEST_HOOKS=1")
			return exitError
		}
		a.testAsk = *testAsk
	}
	if *framesOut != "" {
		if os.Getenv("NEXTGEN_TEST_HOOKS") != "1" {
			fmt.Fprintln(os.Stderr, "nextgen fake run: --test-frames is a test hook; it needs NEXTGEN_TEST_HOOKS=1")
			return exitError
		}
		f, err := os.OpenFile(*framesOut, os.O_WRONLY|os.O_CREATE|os.O_APPEND, 0o600)
		if err != nil {
			fmt.Fprintln(os.Stderr, "nextgen fake run:", err)
			return exitError
		}
		defer f.Close()
		a.frames = func(p []byte) { f.Write(append(append([]byte(nil), p...), '\n')) }
	}
	for {
		wait, code, done := a.connect(*server, *token)
		if done {
			return code
		}
		time.Sleep(wait)
	}
}

type agent struct {
	n         *fakenode.Node
	name      string
	pins      []string // --authority, for https://
	logf      func(string, ...any)
	silence   time.Duration
	base, cap time.Duration
	attempt   int
	seq       uint64
	pmin      int // the protocol versions the Hello offers
	pmax      int
	release   int // the release the Hello names
	// capability is what the Hello carries: nodeproto.CapabilitySignIn unless a test asks for less.
	capability int
	signInsOut string // a test hook's file; see fakeRun
	// gatewaysOut is a test hook's file; see fakeRun.
	gatewaysOut string
	// held is each declared file's content the fake node was given by digest (protocol 15), by
	// its tenant and digest (fetchKey), for as long as an instance of its last set uses it. It
	// is kept across sessions, in memory only: a new process asks again.
	held map[string][]byte
	// testAsk is a test hook's digest, and testAsked whether it was asked; see fakeRun.
	testAsk   string
	testAsked bool
	// frames is a test hook's writer of each received frame; see fakeRun.
	frames func([]byte)
	// meshKey and meshEndpoint are what the Hello publishes for the path between nodes, from
	// protocol 16: a key made for this run, so each start publishes a new one. Empty for none.
	meshKey, meshEndpoint string
}

// jitter is the next reconnect wait: full jitter over base doubling to cap.
func (a *agent) jitter() time.Duration {
	d := a.base << min(a.attempt, 20)
	if d <= 0 || d > a.cap {
		d = a.cap
	}
	a.attempt++
	return time.Duration(rand.Int64N(int64(d) + 1))
}

// connect opens one session and runs it until the connection ends. It returns how long to wait
// before the next attempt, or done with the process's exit code.
func (a *agent) connect(server, token string) (time.Duration, int, bool) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	c, err := nodeproto.Dial(ctx, server, token, nodeproto.DialOptions{Pins: a.pins})
	cancel()
	if err != nil {
		if errors.Is(err, nodeproto.ErrUntrusted) {
			a.logf("untrusted control plane at %s: %v", server, err)
		}
		return a.jitter(), 0, false
	}
	defer c.Close()
	c.Tap = a.frames
	now := time.Now()
	// Offering only versions below this binary's newest, the fake plays an agent of that
	// version: it names that version's pinned schema, and is sent nothing newer.
	schema := nodeproto.SchemaHash()
	if p, ok := nodeproto.Pinned[a.pmax]; ok && a.pmax < nodeproto.ProtocolMax {
		schema = p
	}
	hello := nodeproto.Hello{Node: a.name, Incarnation: a.n.Incarnation, Agent: fakeAgent, Capability: a.capability,
		Schema: schema, Inventory: a.n.Inventory(now),
		ProtocolMin: a.pmin, ProtocolMax: a.pmax, Release: a.release,
		Run: a.n.Run, Classes: []string{"sandbox"}, Runtime: "fake", Boot: a.n.Boot}
	if a.meshKey != "" {
		hello.MeshKey = &a.meshKey
		if a.meshEndpoint != "" {
			hello.MeshEndpoint = &a.meshEndpoint
		}
	}
	if err := nodeproto.Prove(a.n.Key, c.Nonce(), c.Binding(), &hello); err != nil {
		a.logf("proof: %v", err)
		return a.jitter(), 0, false
	}
	if err := c.Send(nodeproto.Msg{Hello: &hello}); err != nil {
		return a.jitter(), 0, false
	}
	c.SetReadDeadline(time.Now().Add(5 * time.Second))
	m, err := c.Recv()
	switch {
	case err != nil:
		return a.jitter(), 0, false
	case m.Refused != nil:
		return a.refused(m.Refused)
	case m.Welcome == nil:
		a.logf("the control plane sent %s before Welcome", m.Kind())
		return a.jitter(), 0, false
	}
	w := m.Welcome
	if a.release > w.ClusterVersion+1 {
		// Above the cluster version plus one: take no work, and ask again later.
		a.logf("takes no work: release %d is above the cluster version %d plus one", a.release, w.ClusterVersion)
		return a.cap, 0, false
	}
	a.logf("welcomed %s", w.Session)
	a.attempt = 0
	if w.SilenceMs > 0 {
		a.silence = time.Duration(w.SilenceMs) * time.Millisecond
	}
	if w.ReconnectMs > 0 && w.ReconnectCapMs > 0 {
		a.base, a.cap = time.Duration(w.ReconnectMs)*time.Millisecond, time.Duration(w.ReconnectCapMs)*time.Millisecond
	}
	if code, done := a.session(c, w.Session, w.Protocol); done {
		return 0, code, true
	}
	return a.jitter(), 0, false
}

// refused acts on a Refused frame, before the Welcome or in a session: S0102 and S0110 stop
// every instance and exit 3, and S0110 also deletes the key and the incarnation, so the next
// start joins as a new node. Others wait the time the refusal names, or a jittered backoff.
func (a *agent) refused(r *nodeproto.Refused) (time.Duration, int, bool) {
	a.logf("refused %s %s", r.Code, r.Message)
	if r.StopAll {
		k, err := a.n.StopAll(time.Now())
		if err != nil {
			a.logf("stopping the instances failed: %v", err)
		}
		if r.Code == "S0110" {
			if err := a.n.Forget(); err != nil {
				a.logf("forgetting the key failed: %v", err)
			}
			a.logf("removed; stopped %d instances", k)
			return 0, exitReplaced, true
		}
		a.logf("replaced by another agent; stopped %d instances", k)
		return 0, exitReplaced, true
	}
	if r.RetryAfterMs > 0 {
		return time.Duration(r.RetryAfterMs)*time.Millisecond + 20*time.Millisecond, 0, false
	}
	return a.jitter(), 0, false
}

// session runs one open session: Assign applies the set, Ping is answered with a report, and
// a report also goes out whenever the inventory changes, checked every 50 ms. A Refused frame
// in the session (S0110) ends it; done is true when the process should exit with code. From
// protocol version 15 the node asks for each declared file's content it lacks (fetcher).
func (a *agent) session(c *nodeproto.Conn, sess nodeproto.SessionNo, protocol int) (code int, done bool) {
	frames := make(chan nodeproto.Msg, 16)
	errc := make(chan error, 1)
	go func() {
		for {
			c.SetReadDeadline(time.Now().Add(a.silence))
			m, err := c.Recv()
			if err != nil {
				errc <- err
				return
			}
			frames <- m
		}
	}()
	var echo, version uint64
	lastGateways, lastOutside, lastSecrets, lastFiles, lastPath := "", "", "", "", ""
	var vols []nodeproto.Volume
	var gws []nodeproto.Gateway
	var insts []nodeproto.Assignment
	var assigned uint64 // the last set's version; version is the last set applied
	fe := &fetcher{a: a, c: c, pending: map[string][]string{}, asked: map[string]bool{}}
	// apply runs the last set once no answer to a FileRequest is awaited (protocol 15), and
	// only then do reports acknowledge it: an agent starts no instance that lacks a file, and an
	// instance of an acknowledged set missing from a report is counted lost. It prints the
	// declared files when they changed.
	apply := func(now time.Time) {
		if fe.awaited > 0 {
			return
		}
		if err := a.n.Assign(insts, now); err != nil {
			a.logf("assign: %v", err)
		}
		version = assigned
		if o := fileLines(insts, a.held); o != lastFiles {
			lastFiles = o
			fmt.Print(o)
		}
	}
	volState := map[ident.ID]string{} // each volume's last reported state, to print changes
	var lost map[ident.ID]string      // volumes told existing and not found, with why
	report := func(inv []nodeproto.Execution, now time.Time) bool {
		a.seq++
		r := nodeproto.Report{Session: sess, Seq: a.seq, Echo: echo, AssignVersion: version, Executions: inv,
			Volumes: volumeReports(vols, lost, a.n.Held(), inv, volState), Gateways: gatewayReports(gws),
			Backups: a.n.BackupRuns()}
		if err := c.Send(nodeproto.Msg{Report: &r}); err != nil {
			return false
		}
		a.n.Sent(inv, now)
		return true
	}
	tick := time.NewTicker(50 * time.Millisecond)
	defer tick.Stop()
	for {
		select {
		case err := <-errc:
			// A frame read before the error, such as a Refused, still counts.
			for len(frames) > 0 {
				if m := <-frames; m.Refused != nil {
					_, code, done := a.refused(m.Refused)
					return code, done
				}
			}
			a.logf("connection lost: %v", err)
			return 0, false
		case m := <-frames:
			now := time.Now()
			switch {
			case m.Refused != nil:
				_, code, done := a.refused(m.Refused)
				return code, done
			case m.Assign != nil:
				lost = a.n.SyncVolumes(m.Assign.Volumes)
				assigned = m.Assign.Version
				vols = m.Assign.Volumes
				gws = m.Assign.Gateways
				if a.signInsOut != "" {
					b, _ := json.Marshal(m.Assign.SignIns)
					os.WriteFile(a.signInsOut, b, 0o600)
				}
				if a.gatewaysOut != "" {
					b, _ := json.Marshal(map[string]any{"gateways": m.Assign.Gateways, "certificates": m.Assign.Certificates})
					if os.WriteFile(a.gatewaysOut+".tmp", b, 0o600) == nil {
						os.Rename(a.gatewaysOut+".tmp", a.gatewaysOut)
					}
				}
				if g := gatewayLines(m.Assign.Gateways, m.Assign.Certificates) + signInLines(m.Assign.SignIns); g != lastGateways {
					lastGateways = g
					fmt.Print(g)
				}
				if o := outsideLines(m.Assign.Instances); o != lastOutside {
					lastOutside = o
					fmt.Print(o)
				}
				if o := secretLines(m.Assign.Instances); o != lastSecrets {
					lastSecrets = o
					fmt.Print(o)
				}
				if o := pathLines(m.Assign); o != lastPath {
					if lastPath = o; o == "" {
						fmt.Println("path: no peer, no caller, no backend's readiness")
					}
					fmt.Print(o)
				}
				insts = m.Assign.Instances
				if protocol >= nodeproto.FileDigestSince {
					if all, by := fileCounts(insts); all > 0 {
						b, _ := json.Marshal(m)
						fmt.Printf("assignment set version %d: %d bytes as sent, %d declared files, %d of them by digest\n", assigned, len(b), all, by)
					}
					if fe.assign(insts) != nil {
						return 0, false
					}
				}
				apply(now)
				inv, _ := a.n.Changed(now)
				if !report(inv, now) {
					return
				}
			case m.Ping != nil:
				echo = m.Ping.Tick
				inv, _ := a.n.Changed(now)
				if !report(inv, now) {
					return
				}
			case m.FileContent != nil:
				fe.answer(m.FileContent)
				apply(now)
			case m.Ack != nil:
				for _, x := range m.Ack.Refused {
					a.logf("report %d: %s %s", m.Ack.Seq, x.Code, x.Message)
				}
			case m.OutputRequest != nil:
				if a.pmax < nodeproto.OutputSince {
					// What an agent of an earlier version does with a message it does not
					// know: Recv refuses the frame, and the connection ends.
					a.logf("connection lost: an output request on a version-%d session", a.pmax)
					return 0, false
				}
				for _, p := range a.n.Output(*m.OutputRequest, now) {
					if c.Send(nodeproto.Msg{Output: &p}) != nil {
						return 0, false
					}
				}
			}
		case now := <-tick.C:
			inv, changed := a.n.Changed(now)
			if changed && !report(inv, now) {
				return
			}
			if a.n.DieDue(now) {
				a.logf("the fake node exits with no goodbye (die)")
				os.Exit(exitError)
			}
		}
	}
}

// fakeReport opens a session as a new agent under a node's name and sends one report about
// one instance. It prints `counted`, or `refused <code> <message>` and exits 2.
func fakeReport(args []string) int {
	fs := flag.NewFlagSet("fake report", flag.ContinueOnError)
	server := fs.String("server", "", "the control plane's URL")
	pin := authorityFlag(fs)
	name := fs.String("node", "", "the node's name")
	token := fs.String("token", "", "the node's bearer token")
	inst := fs.String("instance", "", "the instance the report names")
	gen := fs.Int64("generation", 1, "its placement generation")
	ready := fs.Bool("ready", false, "report it ready")
	if fs.Parse(args) != nil || fs.NArg() > 0 || *server == "" || *name == "" || *token == "" || *inst == "" {
		fmt.Fprintln(os.Stderr, "usage: nextgen "+fakeUsage)
		return exitError
	}
	id, err := ident.Parse(*inst)
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen fake report:", err)
		return exitError
	}
	pins, err := dialPins(*pin)
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen fake report:", err)
		return exitError
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	c, err := nodeproto.Dial(ctx, *server, *token, nodeproto.DialOptions{Pins: pins})
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen fake report:", err)
		return exitError
	}
	defer c.Close()
	hello := nodeproto.Hello{Node: *name, Incarnation: ident.New(), Agent: fakeAgent + " report", Capability: 1,
		Schema: nodeproto.SchemaHash(), Inventory: []nodeproto.Execution{},
		ProtocolMin: nodeproto.ProtocolMin, ProtocolMax: nodeproto.ProtocolMax, Release: release.Version,
		Run: ident.New(), Classes: []string{"sandbox"}, Runtime: "fake"}
	key, err := nodeproto.NewKey()
	if err == nil {
		err = nodeproto.Prove(key, c.Nonce(), c.Binding(), &hello)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen fake report:", err)
		return exitError
	}
	if err := c.Send(nodeproto.Msg{Hello: &hello}); err != nil {
		fmt.Fprintln(os.Stderr, "nextgen fake report:", err)
		return exitError
	}
	c.SetReadDeadline(time.Now().Add(5 * time.Second))
	m, err := c.Recv()
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen fake report:", err)
		return exitError
	}
	if r := m.Refused; r != nil {
		fmt.Printf("refused %s %s\n", r.Code, r.Message)
		return 2
	}
	if m.Welcome == nil {
		fmt.Fprintf(os.Stderr, "nextgen fake report: %s before Welcome\n", m.Kind())
		return exitError
	}
	e := nodeproto.Execution{Instance: id, Generation: *gen, State: "running", UpMs: 10_000, Ready: *ready, EverReady: *ready}
	if *ready {
		e.ReadyForMs, e.MaxReadyForMs = 9_000, 9_000
	}
	r := nodeproto.Report{Session: m.Welcome.Session, Seq: 1, Echo: 0, Executions: []nodeproto.Execution{e}}
	if err := c.Send(nodeproto.Msg{Report: &r}); err != nil {
		fmt.Fprintln(os.Stderr, "nextgen fake report:", err)
		return exitError
	}
	for {
		m, err := c.Recv()
		if err != nil {
			fmt.Fprintln(os.Stderr, "nextgen fake report: no Ack:", err)
			return exitError
		}
		if m.Ack == nil || m.Ack.Seq != 1 {
			continue
		}
		if len(m.Ack.Refused) == 0 {
			fmt.Println("counted")
			return exitOK
		}
		for _, x := range m.Ack.Refused {
			fmt.Printf("refused %s %s\n", x.Code, x.Message)
		}
		return 2
	}
}

// gatewayLines is what the fake node prints when the gateways it holds change: one line per
// gateway, one per route, and one per certificate with its names and expiry, never its key.
// The fake node serves nothing; it shows what the agent would.
func gatewayLines(gws []nodeproto.Gateway, certs []nodeproto.Certificate) string {
	if len(gws) == 0 {
		return "gateways: none\n"
	}
	var b strings.Builder
	for _, g := range gws {
		fmt.Fprintf(&b, "gateway %s %s at %s (%s), %d routes\n", g.Name, g.Class, g.Address, g.Reach, len(g.Routes))
		for _, r := range g.Routes {
			fmt.Fprintf(&b, "  route %s %s -> %s port %d, who %s, where %s, %d backends\n",
				r.Name, r.Host, r.Workload, r.Port, r.Who, r.Where, len(r.Backends))
			if r.ID.IsZero() {
				fmt.Fprintf(&b, "    it carries no identity\n")
			}
			if len(r.Groups) > 0 {
				fmt.Fprintf(&b, "    narrowed to %d groups: %s\n", len(r.Groups), derive.GroupList(r.Groups))
			}
			if r.Who == "members" {
				fmt.Fprintf(&b, "    members: %d\n", len(r.Members)) // plans/first-fifteen-minutes.md, slice 7
			}
			if r.Domain != "" {
				fmt.Fprintf(&b, "    served with the certificate of %s\n", r.Domain)
			}
		}
	}
	for _, c := range certs {
		key := "no key"
		if strings.Contains(c.KeyPEM, "PRIVATE KEY") {
			key = "its key held"
		}
		fmt.Fprintf(&b, "certificate %s: %s, not after %s, %s\n", c.Domain, strings.Join(c.Names, ","), c.NotAfter, key)
	}
	return b.String()
}

// signInLines is what the fake node prints of the sign-ins it is sent: one line per gateway,
// with names, the lifetime and byte counts, and one per gateway key with its version. It
// never prints the client secret, a key or the provider's key set, and keeps none: a SignIn
// is used for these lines and dropped.
func signInLines(sis []nodeproto.SignIn) string {
	var b strings.Builder
	for _, s := range sis {
		cert := "no certificate for its host yet"
		if s.Domain != "" {
			cert = "its host served with the certificate of " + s.Domain
		}
		secret := "no client secret"
		if s.ClientSecret != "" {
			secret = fmt.Sprintf("client secret held (%d bytes)", len(s.ClientSecret))
		}
		ca := "the system's roots"
		if s.CAPEM != "" {
			ca = fmt.Sprintf("the system's roots and one more (%d bytes of PEM)", len(s.CAPEM))
		}
		var ids []string
		for _, k := range s.Keys {
			raw, err := base64.StdEncoding.DecodeString(k.Key)
			if err != nil {
				ids = append(ids, "version "+k.ID+" (not base64)")
				continue
			}
			ids = append(ids, fmt.Sprintf("version %s (%d bytes)", k.ID, len(raw)))
		}
		var set struct {
			Keys []json.RawMessage `json:"keys"`
		}
		json.Unmarshal([]byte(s.JWKS), &set)
		fmt.Fprintf(&b, "sign-in %s: host %s, provider %s (%s), %d keys held, %s\n", s.Gateway, s.Host, s.Provider, s.Issuer, len(s.Keys), secret)
		fmt.Fprintf(&b, "  %s; client %s; a sign-in lasts %s; names people by %s\n", cert, s.ClientID, derive.Lifetime(s.SignedInForMs), s.NameClaim)
		fmt.Fprintf(&b, "  gateway keys, newest first: %s\n", strings.Join(ids, ", "))
		fmt.Fprintf(&b, "  authorization %s; token %s (%s), trusting %s; end session %q\n", s.AuthorizationEndpoint, s.TokenEndpoint, s.TokenAuth, ca, s.EndSessionEndpoint)
		fmt.Fprintf(&b, "  scopes %s; ID token algorithms %s; the provider's key set: %d public keys, %d bytes\n",
			strings.Join(s.Scopes, " "), strings.Join(s.Algs, " "), len(set.Keys), len(s.JWKS))
	}
	return b.String()
}

// gatewayReports is what the fake node says of its gateways: each served, except one at
// 192.0.2.99, which it treats as an address it does not hold, as the agent would refuse it.
func gatewayReports(gws []nodeproto.Gateway) []nodeproto.GatewayReport {
	out := []nodeproto.GatewayReport{}
	for _, g := range gws {
		r := nodeproto.GatewayReport{Name: g.Name, State: "served"}
		if g.Address == "192.0.2.99" {
			r.State, r.Error = "refused", "address 192.0.2.99 is not held by this node; not served"
		}
		out = append(out, r)
	}
	return out
}

// outsideLines is what the fake node prints when an instance's outside destinations change:
// one line per instance that has any. It enforces nothing; it shows what the agent would allow.
func outsideLines(insts []nodeproto.Assignment) string {
	var b strings.Builder
	for _, a := range insts {
		if len(a.Outside) == 0 {
			continue
		}
		var ds []string
		for _, o := range a.Outside {
			ds = append(ds, fmt.Sprintf("%s %s:%d/%s", o.Kind, o.Destination, o.Port, o.Protocol))
		}
		fmt.Fprintf(&b, "outside %s: %s\n", a.Name, strings.Join(ds, ", "))
	}
	return b.String()
}

// fileLines is what the fake node prints when the declared files its instances are given
// change (plans/home-cluster.md, 1.2): one line per file, with its size, SHA-256, mode and
// owner. It prints no content. A file sent by digest (protocol 15) is printed from the content
// held of it, and an instance with a file whose content is not held is not printed.
func fileLines(insts []nodeproto.Assignment, held map[string][]byte) string {
	var b strings.Builder
next:
	for _, a := range insts {
		cs := make([][]byte, len(a.Files))
		for i, f := range a.Files {
			cs[i] = f.Content
			if f.Digest != nil {
				c, ok := held[fetchKey(a, f.Digest.SHA256)]
				if !ok {
					continue next
				}
				cs[i] = c
			}
		}
		for i, f := range a.Files {
			s := sha256.Sum256(cs[i])
			fmt.Fprintf(&b, "file %s generation %d: %s %d bytes sha256 %s mode %04o user %d\n", a.Name, a.Generation, f.Path, len(cs[i]), hex.EncodeToString(s[:]), f.Mode, f.User)
		}
	}
	return b.String()
}

// fileCounts is how many declared files the set sends, and how many of them by digest.
func fileCounts(insts []nodeproto.Assignment) (all, byDigest int) {
	for _, a := range insts {
		for _, f := range a.Files {
			all++
			if f.Digest != nil {
				byDigest++
			}
		}
	}
	return all, byDigest
}

// fetchKey is one content as the fake node holds it: in the instance's tenant, by digest.
func fetchKey(a nodeproto.Assignment, sum string) string {
	return "/" + strings.Join(a.Tenant, "/") + " " + sum
}

// fetcher is one session's side of protocol 15's fetch (plans/release-11.md, decision 9): the
// fake node asks once for each content its set sends by digest and it does not hold, and keeps
// the answer when its bytes match the digest and the size. An answer names its digest only, so
// the keys asked for are kept for each digest, oldest first: the control plane answers in turn.
// A content refused, or whose bytes do not match, is said in a line and not asked for again in
// the session; the fake node runs nothing, so its instance is not failed.
type fetcher struct {
	a       *agent
	c       *nodeproto.Conn
	want    map[string]int64    // each content the last set sends by digest (fetchKey), and its size
	pending map[string][]string // for each digest, the keys asked for, oldest first; "" is the test hook's
	asked   map[string]bool     // each key asked for in this session, answered or not, until dropped
	awaited int
}

// awaiting is whether an answer for key k is still to come.
func (f *fetcher) awaiting(k string) bool {
	_, sum, _ := strings.Cut(k, " ")
	return slices.Contains(f.pending[sum], k)
}

// assign takes a new set: it drops each content no instance uses now, and asks for each it lacks.
func (f *fetcher) assign(insts []nodeproto.Assignment) error {
	f.want = map[string]int64{}
	for _, x := range insts {
		for _, fl := range x.Files {
			if fl.Digest != nil {
				f.want[fetchKey(x, fl.Digest.SHA256)] = fl.Digest.Size
			}
		}
	}
	// A content no instance of the set uses is dropped, and asked for again if a later set
	// uses it; one still awaited stays asked, so it is not asked twice.
	for k := range f.a.held {
		if _, ok := f.want[k]; !ok {
			delete(f.a.held, k)
		}
	}
	for k := range f.asked {
		if _, ok := f.want[k]; !ok && !f.awaiting(k) {
			delete(f.asked, k)
		}
	}
	var first *nodeproto.Assignment
	for i, x := range insts {
		for _, fl := range x.Files {
			if fl.Digest == nil {
				continue
			}
			if first == nil {
				first = &insts[i]
			}
			k := fetchKey(x, fl.Digest.SHA256)
			if _, ok := f.a.held[k]; ok || f.asked[k] {
				continue
			}
			if err := f.ask(x, fl.Digest.SHA256, k); err != nil {
				return err
			}
		}
	}
	if f.a.testAsk != "" && !f.a.testAsked && first != nil {
		f.a.testAsked = true
		f.a.logf("test ask: content sha256 %s, as instance %s generation %d", f.a.testAsk, first.Name, first.Generation)
		return f.ask(*first, f.a.testAsk, "")
	}
	return nil
}

func (f *fetcher) ask(x nodeproto.Assignment, sum, k string) error {
	if k != "" {
		f.asked[k] = true
	}
	f.pending[sum] = append(f.pending[sum], k)
	f.awaited++
	return f.c.Send(nodeproto.Msg{FileRequest: &nodeproto.FileRequest{Instance: x.Instance, Generation: x.Generation, SHA256: sum}})
}

// answer takes one FileContent.
func (f *fetcher) answer(m *nodeproto.FileContent) {
	q := f.pending[m.SHA256]
	if len(q) == 0 {
		f.a.logf("file content sha256 %s came, and was not asked for", m.SHA256)
		return
	}
	k := q[0]
	if f.pending[m.SHA256] = q[1:]; len(q) == 1 {
		delete(f.pending, m.SHA256)
	}
	f.awaited--
	s := sha256.Sum256(m.Content)
	got := hex.EncodeToString(s[:])
	size, wanted := f.want[k]
	switch {
	case k == "" && m.Error != "":
		f.a.logf("test ask: content sha256 %s: refused, %d bytes: %s", m.SHA256, len(m.Content), m.Error)
	case k == "":
		f.a.logf("test ask: content sha256 %s: given, %d bytes, sha256 %s", m.SHA256, len(m.Content), got)
	case m.Error != "":
		f.a.logf("file content sha256 %s not given: %s", m.SHA256, m.Error)
	case !wanted:
		f.a.logf("file content sha256 %s not kept: no instance of the set uses it now", m.SHA256)
	case got != m.SHA256 || int64(len(m.Content)) != size:
		f.a.logf("file content sha256 %s not kept: %d bytes, sha256 %s, and the set says %d bytes", m.SHA256, len(m.Content), got, size)
	default:
		f.a.held[k] = m.Content
		f.a.logf("fetched file content sha256 %s, %d bytes", m.SHA256, len(m.Content))
	}
}

// secretLines is what the fake node prints when the secrets its instances are given change:
// one line per reference, with each field's name and byte count. It never prints a value, and
// it keeps none: the fake node runs nothing.
func secretLines(insts []nodeproto.Assignment) string {
	var b strings.Builder
	for _, a := range insts {
		for _, d := range a.Secrets {
			var fs []string
			for _, v := range d.Values {
				fs = append(fs, fmt.Sprintf("%s %d bytes", v.Field, len(v.Value)))
			}
			to := fmt.Sprintf("file %s mode %04o", d.Path, d.Mode)
			if d.Deliver == "environment" {
				to = "environment"
				if d.Variable != "" {
					to += " " + d.Variable
				}
			}
			if d.Error != "" {
				fmt.Fprintf(&b, "secret %s generation %d: %s version %d: not sent: %s\n", a.Name, a.Generation, d.Secret, d.Version, d.Error)
				continue
			}
			fmt.Fprintf(&b, "secret %s generation %d: %s version %d (%s) as %s\n", a.Name, a.Generation, d.Secret, d.Version, strings.Join(fs, ", "), to)
		}
	}
	return b.String()
}

// volumeReports is what the fake node says of its volumes: it makes each active one (a file in
// its directory), reports it attached while a running instance has it, missing when an
// instance's behaviour is volmissing or when the control plane says it exists and its file is
// gone (lost), and set aside once deleted. It prints each change of state.
func volumeReports(vols []nodeproto.Volume, lost map[ident.ID]string, held []nodeproto.Assignment, inv []nodeproto.Execution, last map[ident.ID]string) []nodeproto.VolumeReport {
	attached, missing := map[ident.ID]bool{}, map[ident.ID]string{}
	for id, why := range lost {
		missing[id] = why
	}
	running := map[ident.ID]bool{}
	for _, e := range inv {
		if e.State == "running" {
			running[e.Instance] = true
		}
		if !e.VolumeMissing.IsZero() {
			missing[e.VolumeMissing] = e.VolumeError
		}
	}
	for _, a := range held {
		for _, at := range a.Volumes {
			if running[a.Instance] {
				attached[at.Volume] = true
			}
		}
	}
	out := []nodeproto.VolumeReport{}
	for _, v := range vols {
		r := nodeproto.VolumeReport{Volume: v.ID, State: "made"}
		switch {
		case v.State == "aside":
			r.State = "aside"
		case missing[v.ID] != "":
			r.State, r.Error = "missing", missing[v.ID]
		case attached[v.ID]:
			r.State = "attached"
		}
		if last[v.ID] != r.State {
			last[v.ID] = r.State
			switch r.State {
			case "made":
				fmt.Printf("volume %s made: %s, %d bytes\n", v.Name, v.Class, v.SizeBytes)
			case "aside":
				fmt.Printf("volume %s set aside for a later purge\n", v.Name)
			default:
				fmt.Printf("volume %s %s\n", v.Name, r.State)
			}
		}
		out = append(out, r)
	}
	return out
}

// pathLines is what the fake node prints when what its set says of the path between nodes
// changes (plans/release-12.md, decision 17): one line per peer with its key, endpoint, node
// address and allowed instances; one per caller of an instance, by the instance's name; and
// one per backend whose readiness the set carries. "" when the set says none of it.
func pathLines(m *nodeproto.Assign) string {
	var b strings.Builder
	for _, p := range m.Peers {
		insts := strings.Join(p.Instances, ",")
		if insts == "" {
			insts = "none"
		}
		fmt.Fprintf(&b, "peer %s key %s endpoint %s node_address %s instances %s\n", p.Name, p.PublicKey, p.Endpoint, p.NodeAddress, insts)
	}
	for _, a := range m.Instances {
		for _, c := range a.Callers {
			var ps []string
			for _, p := range c.Ports {
				ps = append(ps, fmt.Sprintf("%d/%s", p.Port, p.Protocol))
			}
			fmt.Fprintf(&b, "caller of %s: %s on node %s, ports %s\n", a.Name, c.Address, c.Node, strings.Join(ps, ","))
		}
	}
	for _, g := range m.Gateways {
		for _, r := range g.Routes {
			for _, be := range r.Backends {
				if be.Ready != nil {
					fmt.Fprintf(&b, "backend of %s on gateway %s: %s ready %t\n", r.Host, g.Name, be.Address, *be.Ready)
				}
			}
		}
	}
	return b.String()
}
