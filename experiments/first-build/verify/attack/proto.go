package main

// proto: evidence and sessions, attacked with a hand-made agent that speaks the node protocol
// through internal/nodeproto, so each report is exactly what the test says (REPORT-stage2.md,
// "Evidence and sessions"). The server runs at time scale 10 with an 8 s progress deadline.
//
// Each case says what the plan claims and checks it through the client commands (view, node,
// decisions), which read what the control plane believes and what it wrote.

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"encoding/binary"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"sync"
	"time"
	"unsafe"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

func init() { stage2Attacks["proto"] = attackProto }

// --- a hand-made agent ---

type hand struct {
	name, tok string
	inc       ident.ID
	c         *nodeproto.Conn
	sess      nodeproto.SessionNo
	refused   *nodeproto.Refused

	mu       sync.Mutex
	seq      uint64
	tick     uint64
	assign   *nodeproto.Assign
	acks     []nodeproto.Ack
	closed   bool
	state    map[ident.ID]nodeproto.Execution // what the heartbeat reports
	echo     *uint64                          // an echo override for the heartbeat
	beatStop chan struct{}
	sent     int
}

// machine is one agent process's identity beyond its incarnation (protocol 2): the node key,
// which lives in the state directory, and the run, new for each process.
type machine struct {
	key *ecdsa.PrivateKey
	run ident.ID
}

// machines holds each incarnation's own machine: the process that made it. dialHand speaks as
// that process, so its reconnects replace its own connection.
var machines = map[ident.ID]machine{}

func newMachine() machine {
	k, err := nodeproto.NewKey()
	if err != nil {
		panic(err)
	}
	return machine{key: k, run: ident.New()}
}

// dialHand opens a session as node name with incarnation inc and the given inventory, as the
// incarnation's own process. It returns the agent with refused set if the control plane
// refused it.
func dialHand(s *server, name, tok string, inc ident.ID, inv []nodeproto.Execution) (*hand, error) {
	m, ok := machines[inc]
	if !ok {
		m = newMachine()
		machines[inc] = m
	}
	return dialAs(s, name, tok, inc, m, inv)
}

// dialAs opens a session as a given machine: a key and a run.
func dialAs(s *server, name, tok string, inc ident.ID, who machine, inv []nodeproto.Execution) (*hand, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	c, err := nodeproto.Dial(ctx, s.base, tok, nodeproto.DialOptions{})
	cancel()
	if err != nil {
		return nil, err
	}
	if inv == nil {
		inv = []nodeproto.Execution{}
	}
	h := &hand{name: name, tok: tok, inc: inc, c: c, state: map[ident.ID]nodeproto.Execution{}}
	hello := &nodeproto.Hello{Node: name, Incarnation: inc, Agent: "verify/hand", Capability: 1,
		Schema: nodeproto.SchemaHash(), Inventory: inv, ProtocolMin: nodeproto.ProtocolMin, ProtocolMax: nodeproto.ProtocolMax,
		Release: 1, Run: who.run, Classes: []string{"sandbox"}, Runtime: "verify"}
	if err := nodeproto.Prove(who.key, c.Nonce(), c.Binding(), hello); err != nil {
		return nil, err
	}
	if err := c.Send(nodeproto.Msg{Hello: hello}); err != nil {
		return nil, err
	}
	c.SetReadDeadline(time.Now().Add(5 * time.Second))
	m, err := c.Recv()
	if err != nil {
		return nil, err
	}
	if m.Refused != nil {
		h.refused = m.Refused
		c.Close()
		return h, nil
	}
	if m.Welcome == nil {
		return nil, fmt.Errorf("got %s before Welcome", m.Kind())
	}
	h.sess = m.Welcome.Session
	c.SetReadDeadline(time.Time{})
	go h.read()
	return h, nil
}

func (h *hand) read() {
	for {
		m, err := h.c.Recv()
		h.mu.Lock()
		if err != nil {
			h.closed = true
			h.mu.Unlock()
			return
		}
		switch {
		case m.Ping != nil:
			h.tick = m.Ping.Tick
		case m.Assign != nil:
			a := *m.Assign
			h.assign = &a
		case m.Ack != nil:
			h.acks = append(h.acks, *m.Ack)
		}
		h.mu.Unlock()
	}
}

func (h *hand) isClosed() bool { h.mu.Lock(); defer h.mu.Unlock(); return h.closed }

// send sends one report. seq 0 takes the next number; sess nil names the agent's own session.
func (h *hand) send(seq uint64, sess *nodeproto.SessionNo, echo *uint64, ex []nodeproto.Execution) error {
	h.mu.Lock()
	if seq == 0 {
		h.seq++
		seq = h.seq
	} else if seq > h.seq {
		h.seq = seq
	}
	e := h.tick
	if echo != nil {
		e = *echo
	}
	var av uint64
	if h.assign != nil {
		av = h.assign.Version
	}
	s := h.sess
	if sess != nil {
		s = *sess
	}
	h.mu.Unlock()
	if ex == nil {
		ex = []nodeproto.Execution{}
	}
	h.mu.Lock()
	h.sent++
	h.mu.Unlock()
	return h.c.Send(nodeproto.Msg{Report: &nodeproto.Report{Session: s, Seq: seq, Echo: e, AssignVersion: av, Executions: ex}})
}

func (h *hand) inventory() []nodeproto.Execution {
	h.mu.Lock()
	defer h.mu.Unlock()
	var ex []nodeproto.Execution
	for _, e := range h.state {
		ex = append(ex, e)
	}
	return ex
}

// beat sends the state map every 200 ms until stopped.
func (h *hand) beat() {
	stop := make(chan struct{})
	h.beatStop = stop
	go func() {
		t := time.NewTicker(200 * time.Millisecond)
		defer t.Stop()
		for {
			select {
			case <-stop:
				return
			case <-t.C:
				h.mu.Lock()
				echo := h.echo
				h.mu.Unlock()
				if h.send(0, nil, echo, h.inventory()) != nil {
					return
				}
			}
		}
	}()
}

func (h *hand) stopBeat() {
	if h.beatStop != nil {
		close(h.beatStop)
		h.beatStop = nil
		time.Sleep(50 * time.Millisecond)
	}
}

// assigned waits for an assignment of workload name, at least generation gen.
func (h *hand) assigned(name string, gen int64, within time.Duration) (nodeproto.Assignment, bool) {
	for end := time.Now().Add(within); time.Now().Before(end); time.Sleep(50 * time.Millisecond) {
		h.mu.Lock()
		a := h.assign
		h.mu.Unlock()
		if a == nil {
			continue
		}
		for _, x := range a.Instances {
			if x.WorkloadName == name && x.Generation >= gen {
				return x, true
			}
		}
	}
	return nodeproto.Assignment{}, false
}

func (h *hand) lastRefusals() []nodeproto.ItemRefused {
	h.mu.Lock()
	defer h.mu.Unlock()
	var r []nodeproto.ItemRefused
	for _, a := range h.acks {
		r = append(r, a.Refused...)
	}
	h.acks = nil
	return r
}

func readyExec(a nodeproto.Assignment) nodeproto.Execution {
	return nodeproto.Execution{Instance: a.Instance, Generation: a.Generation, State: "running", UpMs: 5000, Ready: true,
		ReadyForMs: 4000, EverReady: true, MaxReadyForMs: 4000,
		PortsAccepting: []nodeproto.PortResult{{Port: 8080, Accepting: true}}, Listening: []int{8080}}
}

func notReadyExec(a nodeproto.Assignment) nodeproto.Execution {
	return nodeproto.Execution{Instance: a.Instance, Generation: a.Generation, State: "running", UpMs: 300,
		PortsAccepting: []nodeproto.PortResult{{Port: 8080, Accepting: false, Error: "refused"}}, Listening: []int{}}
}

// --- the client commands ---

func cli(s *server, tok string, args ...string) string {
	cmd := exec.Command(*bin, append(args, "--dir", s.dir)...)
	cmd.Env = append(os.Environ(), "NEXTGEN_TOKEN="+tok)
	b, _ := cmd.CombinedOutput()
	return strings.TrimSpace(string(b))
}

func waitCLI(s *server, tok, want string, within time.Duration, args ...string) (string, bool) {
	var out string
	for end := time.Now().Add(within); time.Now().Before(end); time.Sleep(100 * time.Millisecond) {
		out = cli(s, tok, args...)
		if out == want {
			return out, true
		}
	}
	return out, false
}

func attackProto() bool {
	ok := true
	tf, toks := makeTokens("proto", "owner")
	own := toks["owner"]
	nodeTok := map[string]string{}
	for _, n := range []string{"fake-a", "fake-b"} {
		b, err := exec.Command(*bin, "token", "add", "--file", tf, "--node", n).Output()
		if err != nil {
			panic(err)
		}
		l := strings.Split(strings.TrimSpace(string(b)), "\n")
		nodeTok[n] = l[len(l)-1]
	}
	s := newServer("proto", tf, []string{"NEXTGEN_TEST_HOOKS=1"}, "--time-scale", "10", "--progress-deadline", "8s")
	s.start()
	defer s.stop()
	c := s.as(own)
	c.must("root", put("tenant", "pt", map[string]any{}))
	wfields := func(extra map[string]any) map[string]any {
		f := map[string]any{"image": "docker.io/library/busybox:1.37", "command": []string{"sleep", "3600"}, "ready_within": "1s", "ports": []map[string]any{{"port": 8080}}}
		for k, v := range extra {
			f[k] = v
		}
		return f
	}
	view := func(w, f string) string { return cli(s, own, "view", "workload", w, "--tenant", "pt", "--field", f) }
	last := func() string { return cli(s, own, "status", "--field", "last") }
	decCount := func(from string, a ...string) int {
		n, _ := strconv.Atoi(cli(s, own, append([]string{"decisions", "--from", from, "--count"}, a...)...))
		return n
	}

	// T0: the baseline. A works as an agent.
	incA := ident.New()
	A, err := dialHand(s, "fake-a", nodeTok["fake-a"], incA, nil)
	if err != nil || A.refused != nil {
		panic(fmt.Sprintf("A: %v %v", err, A))
	}
	A.beat()
	c.must("pt", put("workload", "w1", wfields(nil)))
	a1, got := A.assigned("w1", 1, 10*time.Second)
	if !got {
		panic("w1 not assigned to A")
	}
	A.mu.Lock()
	A.state[a1.Instance] = readyExec(a1)
	A.mu.Unlock()
	if o, conv := waitCLI(s, own, "converged", 10*time.Second, "view", "workload", "w1", "--tenant", "pt", "--field", "outcome.state"); !conv {
		panic("baseline: w1 did not converge: " + o)
	}
	say("T0 baseline: a hand-made agent's ready report converged w1 (session %s)", A.sess)

	// T1: a ready report that echoes a tick the control plane never sent is stale.
	c.must("pt", put("workload", "w2", wfields(nil)))
	a2, _ := A.assigned("w2", 1, 10*time.Second)
	bad := uint64(1 << 40)
	A.mu.Lock()
	A.echo = &bad
	A.state[a2.Instance] = readyExec(a2)
	A.mu.Unlock()
	time.Sleep(3 * time.Second)
	if st, r := view("w2", "outcome.state"), view("w2", "ready"); st != "progressing" || r != "unknown" {
		broke(&ok, "T1: a report echoing an unknown tick made w2 %s, %s", st, r)
	} else {
		say("T1 unknown echo: w2 stays progressing and reads unknown")
	}
	// An old tick: echo 1, long ago.
	one := uint64(1)
	A.mu.Lock()
	A.echo = &one
	A.mu.Unlock()
	time.Sleep(2 * time.Second)
	if st := view("w2", "outcome.state"); st != "progressing" {
		broke(&ok, "T1b: a report echoing an old tick converged w2: %s", st)
	} else {
		say("T1b old echo: w2 stays progressing")
	}
	A.mu.Lock()
	A.echo = nil
	A.mu.Unlock()
	if _, conv := waitCLI(s, own, "converged", 10*time.Second, "view", "workload", "w2", "--tenant", "pt", "--field", "outcome.state"); !conv {
		broke(&ok, "T1c: w2 did not converge on fresh reports")
	}

	// T2: fake-b reports w1's instance ready, and an instance it invents: E0102 and E0106.
	B, err := dialHand(s, "fake-b", nodeTok["fake-b"], ident.New(), nil)
	if err != nil || B.refused != nil {
		panic(fmt.Sprintf("B: %v", err))
	}
	from := last()
	B.send(0, nil, nil, []nodeproto.Execution{readyExec(a1), readyExec(nodeproto.Assignment{Instance: ident.New(), Generation: 1})})
	time.Sleep(500 * time.Millisecond)
	codes := []string{}
	for _, r := range B.lastRefusals() {
		codes = append(codes, r.Code)
	}
	say("T2 another node's report: refused %v; decisions since %d (fake-b's first join is 1 of them)", codes, decCount(from))
	if strings.Join(codes, " ") != "E0102 E0106" {
		broke(&ok, "T2: refusals %v, want E0102 E0106", codes)
	}

	// T3: an old generation and a future one count for nothing. w1 gets a new revision that
	// needs a new generation (env), so its new outcome is progressing; A then reports the old
	// generation ready and a made-up generation 99 ready, while generation 2 is not ready.
	c.must("pt", put("workload", "w1", wfields(map[string]any{"env": map[string]string{"X": "1"}})))
	a1b, got := A.assigned("w1", 2, 10*time.Second)
	if !got {
		broke(&ok, "T3: w1 did not get generation 2")
	} else {
		A.mu.Lock()
		A.state[a1.Instance] = notReadyExec(a1b)
		A.mu.Unlock()
		A.stopBeat()
		for i := 0; i < 10; i++ {
			old := readyExec(a1)
			fut := readyExec(a1)
			fut.Generation = 99
			A.send(0, nil, nil, append(A.inventory(), old, fut))
			time.Sleep(200 * time.Millisecond)
		}
		if st := view("w1", "outcome.state"); st != "progressing" {
			broke(&ok, "T3: reports for generation 1 and 99 made w1's new outcome %s", st)
		} else {
			say("T3 old and future generations: w1's new outcome stays progressing (gen %s)", view("w1", "instance.generation"))
		}
		A.beat()
		A.mu.Lock()
		A.state[a1.Instance] = readyExec(a1b)
		A.mu.Unlock()
		waitCLI(s, own, "converged", 10*time.Second, "view", "workload", "w1", "--tenant", "pt", "--field", "outcome.state")
	}

	// T4: a replayed and an out-of-order report. After seq N, a report with a lower number that
	// says w2 exited is ignored; so is the same number again with different content.
	A.stopBeat()
	from = last()
	A.mu.Lock()
	n := A.seq + 50
	A.mu.Unlock()
	A.send(n, nil, nil, A.inventory())
	exitd := readyExec(a2)
	exitd.State, exitd.Ready, exitd.Exit = "exited", false, &nodeproto.Exit{Code: 1, RanMs: 6000}
	inv := []nodeproto.Execution{readyExec(a1b), exitd}
	A.send(n-10, nil, nil, inv)
	A.send(n, nil, nil, inv)
	A.beat()
	time.Sleep(1500 * time.Millisecond)
	if k := decCount(from, "--tenant", "pt", "--workload", "w2"); k != 0 || view("w2", "instance.generation") != "1" {
		broke(&ok, "T4: a replayed or out-of-order report counted: %d decisions for w2, generation %s", k, view("w2", "instance.generation"))
	} else {
		say("T4 replayed (same seq) and out-of-order (lower seq) reports of an exit: ignored, 0 decisions")
	}

	// T5: a report naming the session before. A's incarnation opens a second connection (session
	// S2), then sends a report on it naming S1 that says w2 exited: the connection closes (E0101)
	// and nothing counts.
	A.stopBeat()
	s1 := A.sess
	A2, err := dialHand(s, "fake-a", nodeTok["fake-a"], incA, A.inventory())
	if err != nil || A2.refused != nil {
		broke(&ok, "T5: the same incarnation's second connection: %v %+v", err, A2)
	} else {
		A2.state = A.state
		from = last()
		A2.send(0, &s1, nil, inv)
		time.Sleep(500 * time.Millisecond)
		closed := A2.isClosed()
		if !closed || decCount(from, "--tenant", "pt") != 0 {
			broke(&ok, "T5: a report naming %s on %s's connection: closed %v, %d decisions", s1, A2.sess, closed, decCount(from, "--tenant", "pt"))
		} else {
			say("T5 a report naming the old session %s on session %s's connection: closed, nothing counted", s1, A2.sess)
		}
		time.Sleep(200 * time.Millisecond)
		say("T5 the first connection after the second opened: closed %v", A.isClosed())
	}
	// Reopen A for what follows.
	A, err = dialHand(s, "fake-a", nodeTok["fake-a"], incA, func() []nodeproto.Execution {
		return []nodeproto.Execution{readyExec(a1b), readyExec(a2)}
	}())
	if err != nil || A.refused != nil {
		panic(fmt.Sprintf("reopen A: %v %+v", err, A))
	}
	A.state[a1.Instance], A.state[a2.Instance] = readyExec(a1b), readyExec(a2)
	A.beat()
	time.Sleep(time.Second)

	// T6: frames that break the protocol: a length over the 4 MiB limit, a wrong format byte, and
	// a frame with two messages. Each closes only that connection, and writes nothing.
	for _, tc := range []struct {
		name string
		raw  []byte
	}{
		{"a 5 MiB length", frameHeader(1, 5<<20)},
		{"format byte 2", append(frameHeader(2, 2), '{', '}')},
		{"two messages", func() []byte {
			p := []byte(`{"ping":{"tick":1},"report":{"seq":1}}`)
			return append(frameHeader(1, len(p)), p...)
		}()},
	} {
		X, err := dialHand(s, "fake-a", nodeTok["fake-a"], incA, A.inventory())
		if err != nil || X.refused != nil {
			broke(&ok, "T6 %s: could not open: %v", tc.name, err)
			continue
		}
		from = last()
		rawWrite(X.c, tc.raw)
		time.Sleep(400 * time.Millisecond)
		say("T6 %s: connection closed %v, decisions %d", tc.name, X.isClosed(), decCount(from))
		if !X.isClosed() || decCount(from) != 0 {
			broke(&ok, "T6 %s: closed %v, %d decisions", tc.name, X.isClosed(), decCount(from))
		}
		X.c.Close()
	}
	// A's own connection was replaced by each X; open it again.
	A.stopBeat()
	A, _ = dialHand(s, "fake-a", nodeTok["fake-a"], incA, []nodeproto.Execution{readyExec(a1b), readyExec(a2)})
	A.state[a1.Instance], A.state[a2.Instance] = readyExec(a1b), readyExec(a2)
	A.beat()
	time.Sleep(time.Second)

	// T7: a half-open agent: it stops sending and reading but keeps the socket. The control plane
	// closes the connection after the silence timeout and writes nothing, even after expiry.
	A.stopBeat()
	from = last()
	A.mu.Lock()
	sent0 := A.sent
	A.mu.Unlock()
	t7 := time.Now()
	time.Sleep(5 * time.Second) // past silence (1.5 s) and expiry (3 s)
	A.mu.Lock()
	sent1 := A.sent
	A.mu.Unlock()
	say("T7 half-open for 5 s (reports sent meanwhile: %d): connection closed %v; session %q; ready w1 %s; decisions %d",
		sent1-sent0, A.isClosed(), cli(s, own, "node", "fake-a", "--field", "session"), view("w1", "ready"), decCount(from))
	if lb, err := os.ReadFile(s.errLog); err == nil {
		var keep []string
		for _, l := range strings.Split(string(lb), "\n") {
			if strings.Contains(l, "node fake-a") {
				keep = append(keep, l)
			}
		}
		say("T7 the server's last lines about fake-a (the half-open began at %s):\n%s", t7.Format("15:04:05.000"), indent(strings.Join(keep[max(0, len(keep)-6):], "\n")))
	}
	if decCount(from) != 0 {
		broke(&ok, "T7: decisions written at a half-open agent's expiry")
	}

	// T8: the incarnation is a claim, not a credential. A second "machine" with fake-a's token
	// reads fake-a's incarnation from the API and says it in its Hello, with an empty inventory.
	// Protocol 2 binds the incarnation to the node key (S0109), and refuses a second live
	// process of one incarnation (S0108) without touching the open session.
	A, _ = dialHand(s, "fake-a", nodeTok["fake-a"], incA, []nodeproto.Execution{readyExec(a1b), readyExec(a2)})
	A.state[a1.Instance], A.state[a2.Instance] = readyExec(a1b), readyExec(a2)
	A.beat()
	time.Sleep(time.Second)
	from = last()
	sess0 := cli(s, own, "node", "fake-a", "--field", "session")
	stolen, _ := ident.Parse(cli(s, own, "node", "fake-a", "--field", "incarnation"))
	t8 := func(what, want string, who machine) {
		codes := map[string]int{}
		for i := 0; i < 5; i++ {
			Z, err := dialAs(s, "fake-a", nodeTok["fake-a"], stolen, who, []nodeproto.Execution{})
			switch {
			case err != nil:
				codes["error: "+err.Error()]++
			case Z.refused != nil:
				codes[Z.refused.Code]++
				if i == 0 {
					say("T8 %s: refused %s %s", what, Z.refused.Code, Z.refused.Message)
				}
			default:
				codes["welcomed"]++
				Z.c.Close()
			}
			time.Sleep(300 * time.Millisecond)
		}
		sess1 := cli(s, own, "node", "fake-a", "--field", "session")
		say("T8 %s, 5 tries in 1.5 s: %v; fake-a's session %s -> %s; A's connection closed %v; decisions %d",
			what, codes, sess0, sess1, A.isClosed(), decCount(from))
		if codes[want] != 5 || sess1 != sess0 || A.isClosed() || decCount(from) != 0 {
			broke(&ok, "T8 %s: %v, want %s every time with no session churn (session %s -> %s, A closed %v, %d decisions)",
				what, codes, want, sess0, sess1, A.isClosed(), decCount(from))
		}
	}
	// (a) A stolen incarnation, with the second machine's own key.
	t8("a second machine claiming fake-a's incarnation with its own key", "S0109", newMachine())
	// (b) A copied state directory: the same key and incarnation, a new process.
	t8("a clone with fake-a's key and incarnation, a second process", "S0108", machine{key: machines[incA].key, run: ident.New()})
	A.stopBeat()
	A.c.Close()

	// T9: a session number from before a restart. kill -9 and restart the server on the same
	// address; A comes back (same incarnation); a report naming the old session on the new
	// connection closes it.
	addr := strings.TrimPrefix(s.base, "http://")
	s.kill9()
	s.flags = append(s.flags, "--listen", addr)
	s.start()
	A, err = dialHand(s, "fake-a", nodeTok["fake-a"], incA, []nodeproto.Execution{readyExec(a1b), readyExec(a2)})
	if err != nil || A.refused != nil {
		broke(&ok, "T9: A could not reconnect after the restart: %v %+v", err, A)
	} else {
		old := s1
		from = last()
		A.send(0, &old, nil, inv)
		time.Sleep(400 * time.Millisecond)
		say("T9 after a restart, new session %s; a report naming %s: closed %v, decisions %d", A.sess, old, A.isClosed(), decCount(from))
		if !A.isClosed() || decCount(from, "--tenant", "pt") != 0 {
			broke(&ok, "T9: a report naming a session from before the restart was not refused")
		}
	}

	// T10: a retired workload's instance: E0106.
	A, _ = dialHand(s, "fake-a", nodeTok["fake-a"], incA, []nodeproto.Execution{readyExec(a1b), readyExec(a2)})
	A.state[a1.Instance], A.state[a2.Instance] = readyExec(a1b), readyExec(a2)
	A.beat()
	c.apply("pt", "", del("workload", "w2"))
	time.Sleep(500 * time.Millisecond)
	A.mu.Lock()
	st := readyExec(a2)
	st.State, st.Ready = "stopped", false
	A.state[a2.Instance] = st
	A.mu.Unlock()
	time.Sleep(2 * time.Second)
	A.mu.Lock()
	delete(A.state, a2.Instance)
	A.mu.Unlock()
	time.Sleep(time.Second)
	A.stopBeat()
	A.lastRefusals()
	A.send(0, nil, nil, []nodeproto.Execution{readyExec(a1b), readyExec(a2)})
	time.Sleep(400 * time.Millisecond)
	rc := []string{}
	for _, r := range A.lastRefusals() {
		rc = append(rc, r.Code)
	}
	say("T10 a report about retired w2's instance: refused %v", rc)
	if strings.Join(rc, " ") != "E0106" {
		broke(&ok, "T10: refusals %v, want E0106", rc)
	}
	// T11: one agent, its own incarnation, that applies its assignment set (it reports the set's
	// version) but whose runtime never holds the executions: every report is an empty inventory.
	// A lost execution restarts at once with no backoff, so each report can write a restart.
	A.stopBeat()
	c.must("pt", put("workload", "w9", wfields(nil)))
	A, _ = dialHand(s, "fake-a", nodeTok["fake-a"], incA, []nodeproto.Execution{readyExec(a1b)})
	A.state[a1.Instance] = readyExec(a1b)
	A.beat()
	time.Sleep(time.Second)
	A.stopBeat()
	a9, _ := A.assigned("w9", 1, 5*time.Second)
	from = last()
	g0 := view("w9", "instance.generation")
	t11 := time.Now()
	for time.Since(t11) < 6*time.Second {
		A.send(0, nil, nil, []nodeproto.Execution{readyExec(a1b)})
		time.Sleep(100 * time.Millisecond)
	}
	k := decCount(from, "--tenant", "pt", "--workload", "w9")
	say("T11 an agent that acknowledges w9 (generation %d) but never reports it, one report per 100 ms for 6 s (one scaled minute): %d decisions for w9, generation %s -> %s",
		a9.Generation, k, g0, view("w9", "instance.generation"))
	if k > 14 {
		broke(&ok, "T11: %d decisions for one workload in one scaled minute from lost executions, which restart at once with no backoff (the table's worst is 27 in ten scaled minutes)", k)
	}
	invariants(&ok, c, "after proto")
	return ok
}

func frameHeader(format byte, n int) []byte {
	b := make([]byte, 5)
	b[0] = format
	binary.BigEndian.PutUint32(b[1:], uint32(n))
	return b
}

// rawWrite writes bytes under the protocol, through the connection's unexported net.Conn,
// reached with reflect and unsafe so no product code changes.
func rawWrite(c *nodeproto.Conn, b []byte) {
	f := reflect.ValueOf(c).Elem().FieldByName("nc")
	nc := *(*net.Conn)(unsafe.Pointer(f.UnsafeAddr()))
	nc.Write(b)
}

func indent(s string) string {
	var buf bytes.Buffer
	for _, l := range strings.Split(s, "\n") {
		buf.WriteString("    " + l + "\n")
	}
	return strings.TrimRight(buf.String(), "\n")
}

var _ = filepath.Join
