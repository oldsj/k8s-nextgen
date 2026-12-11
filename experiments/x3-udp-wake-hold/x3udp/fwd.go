package main

import (
	"errors"
	"flag"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"strings"
	"sync"
	"syscall"
	"time"
)

// waker is what the two shapes share: one wake for however many clients wait, a readiness
// check, and a bound on what is held. It runs the wake command once, probes the port until it is
// bound, and then calls release; on a failure it calls fail and refuses to wake again for the
// back-off, so a crashing server is not restarted for every datagram.
type waker struct {
	mu           sync.Mutex
	state        string // asleep | waking | awake | backoff
	backoffUntil time.Time
	target       *net.UDPAddr
	cmd          string
	aliveCmd     string // a shell command that succeeds while the workload runs; "" for none
	readyTimeout time.Duration
	failBackoff  time.Duration
	release      func() // called with mu held, once ready
	fail         func() // called with mu held, when the wake failed
}

func ms(d time.Duration) float64 { return float64(d.Microseconds()) / 1000 }

// admit says what to do with a datagram that arrives now: "pass", "hold" or "drop". It starts
// the wake on the first datagram while asleep. Called with mu held.
func (w *waker) admit() string {
	if w.state == "backoff" && time.Now().After(w.backoffUntil) {
		w.state = "asleep"
	}
	switch w.state {
	case "awake":
		return "pass"
	case "backoff":
		return "drop"
	case "asleep":
		w.state = "waking"
		go w.wake()
	}
	return "hold"
}

func (w *waker) wake() {
	t0 := time.Now()
	event("wake-start", "cmd", w.cmd)
	out, err := exec.Command("sh", "-c", w.cmd).CombinedOutput()
	t1 := time.Now()
	e := ""
	if err != nil {
		e = err.Error()
	}
	event("wake-cmd-done", "ms", ms(t1.Sub(t0)), "err", e, "out", strings.TrimSpace(string(out)))
	ok, probes, refused := false, 0, 0
	if err == nil {
		var alive func() bool
		if w.aliveCmd != "" {
			alive = func() bool { return exec.Command("sh", "-c", w.aliveCmd).Run() == nil }
		}
		ok, probes, refused = waitReady(w.target, t0.Add(w.readyTimeout), alive)
	}
	t2 := time.Now()
	w.mu.Lock()
	defer w.mu.Unlock()
	if !ok {
		w.state = "backoff"
		w.backoffUntil = time.Now().Add(w.failBackoff)
		event("wake-failed", "ms", ms(t2.Sub(t0)), "probes", probes, "refused", refused)
		w.fail()
		return
	}
	w.state = "awake"
	event("ready", "ms", ms(t2.Sub(t0)), "probe_ms", ms(t2.Sub(t1)), "probes", probes, "refused", refused)
	w.release()
}

type flow struct {
	client                       *net.UDPAddr
	up                           *net.UDPConn
	held                         [][]byte
	heldBytes, heldMax           int
	in, dropped, delivered, outs int
	firstIn                      time.Time
}

// fwd is shape (a): a forwarder on the node that owns the public port. Each client gets its
// own connected socket to the workload, so replies go back to that client from the public port.
// The workload sees the node's address and a port of the forwarder's, not the client's.
func fwd(args []string) {
	fs := flag.NewFlagSet("fwd", flag.ExitOnError)
	listen := fs.String("listen", "172.31.0.1:19132", "the public address and port")
	target := fs.String("target", "10.78.0.2:19132", "the workload's address and port")
	cmd := fs.String("wake", "true", "shell command that starts the workload")
	alive := fs.String("alive", "", "shell command that succeeds while the workload runs")
	mode := fs.String("mode", "hold", "hold: keep datagrams until ready; drop: drop them, as a hook that cannot hold would")
	holdMax := fs.Int("hold", 32, "datagrams held per client")
	holdBytes := fs.Int("hold-bytes", 64<<10, "bytes held per client")
	holdAll := fs.Int("hold-all", 4096, "datagrams held across all clients")
	readyTimeout := fs.Duration("ready-timeout", 90*time.Second, "")
	failBackoff := fs.Duration("fail-backoff", 2*time.Second, "")
	fs.Parse(args)
	pub, err := net.ListenUDP("udp4", mustAddr(*listen))
	if err != nil {
		event("fatal", "err", err.Error())
		os.Exit(1)
	}
	tgt := mustAddr(*target)
	flows := map[string]*flow{}
	order := []*flow{}
	totalHeld := 0
	w := &waker{state: "asleep", target: tgt, cmd: *cmd, aliveCmd: *alive, readyTimeout: *readyTimeout, failBackoff: *failBackoff}
	w.release = func() {
		for _, f := range order {
			if len(f.held) == 0 {
				continue
			}
			for _, d := range f.held {
				f.up.Write(d)
				f.delivered++
			}
			event("release", "client", f.client.String(), "datagrams", len(f.held), "bytes", f.heldBytes, "dropped", f.dropped)
			f.held, f.heldBytes = nil, 0
		}
		totalHeld = 0
	}
	w.fail = func() {
		for _, f := range order {
			if len(f.held) > 0 {
				event("discard", "client", f.client.String(), "datagrams", len(f.held))
			}
			f.dropped += len(f.held)
			f.held, f.heldBytes = nil, 0
		}
		totalHeld = 0
	}
	newFlow := func(c *net.UDPAddr) *flow {
		up, err := net.DialUDP("udp4", nil, tgt)
		if err != nil {
			event("dial", "err", err.Error())
			return nil
		}
		f := &flow{client: c, up: up, firstIn: time.Now()}
		go func() {
			buf := make([]byte, 65536)
			for {
				n, err := up.Read(buf)
				if err != nil {
					if errors.Is(err, syscall.ECONNREFUSED) {
						continue // an ICMP port unreachable from before the port was bound
					}
					return
				}
				pub.WriteToUDP(buf[:n], c)
				w.mu.Lock()
				f.outs++
				first := f.outs == 1
				w.mu.Unlock()
				if first {
					event("first-reply-out", "client", c.String(), "ms_since_first_in", ms(time.Since(f.firstIn)))
				}
			}
		}()
		return f
	}
	go func() {
		s := make(chan os.Signal, 1)
		signal.Notify(s, syscall.SIGTERM, syscall.SIGINT)
		<-s
		w.mu.Lock()
		for _, f := range order {
			event("flow", "client", f.client.String(), "in", f.in, "held_max", f.heldMax, "dropped", f.dropped, "delivered", f.delivered, "replies_out", f.outs)
		}
		os.Exit(0)
	}()
	event("listening", "listen", *listen, "target", *target, "mode", *mode, "hold", *holdMax, "hold_bytes", *holdBytes)
	buf := make([]byte, 65536)
	for {
		n, c, err := pub.ReadFromUDP(buf)
		if err != nil {
			continue
		}
		d := append([]byte(nil), buf[:n]...)
		w.mu.Lock()
		f := flows[c.String()]
		if f == nil {
			if f = newFlow(c); f == nil {
				w.mu.Unlock()
				continue
			}
			flows[c.String()] = f
			order = append(order, f)
			event("first-in", "client", c.String(), "state", w.state, "len", n)
		}
		f.in++
		switch w.admit() {
		case "pass":
			f.up.Write(d)
			f.delivered++
		case "drop":
			f.dropped++
		case "hold":
			if *mode == "drop" || len(f.held) >= *holdMax || f.heldBytes+n > *holdBytes || totalHeld >= *holdAll {
				f.dropped++
				break
			}
			f.held = append(f.held, d)
			f.heldBytes += n
			totalHeld++
			f.heldMax = max(f.heldMax, len(f.held))
		}
		w.mu.Unlock()
	}
}
