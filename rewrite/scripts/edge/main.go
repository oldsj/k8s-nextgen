// Command edge tries `ng-edge gateway` from outside, for scripts/edge.sh, which gives it a
// network of its own. It is the agent on one side, with a state and listening sockets, the
// applications on the other, and the clients: well-behaved, broken and hostile. Standard library
// only.
//
//	edge -edge PATH -uid UID -work DIR [-figures]
//
// Every check prints one line. Exits 0 only when all hold.
package main

import (
	"bytes"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

var (
	failed   int
	printing sync.Mutex
)

func check(name string, err error) {
	printing.Lock()
	defer printing.Unlock()
	if err != nil {
		failed++
		fmt.Printf("FAIL  %s: %v\n", name, err)
		return
	}
	fmt.Printf("ok    %s\n", name)
}

func note(format string, args ...any) {
	printing.Lock()
	defer printing.Unlock()
	fmt.Printf("      "+format+"\n", args...)
}

func wants(what string, want, got any) error {
	if w, g := fmt.Sprint(want), fmt.Sprint(got); w != g {
		return fmt.Errorf("%s: want %s, got %s", what, w, g)
	}
	return nil
}

// budget holds a figure of PLAN.md, section 5, to its row, on a machine that is told to.
func budget(name string, err error) {
	if err != nil && !figures {
		note("%s: %v; not judged on this machine", name, err)
		return
	}
	check(name, err)
}

// edge is one running gateway.
type edge struct {
	cmd *exec.Cmd
	log bytes.Buffer
	end chan struct{}
}

var binary_, work string
var uid int
var figures bool

func start(socket string) (*edge, error) {
	id := strconv.Itoa(uid)
	e := &edge{end: make(chan struct{}), cmd: exec.Command("setpriv", "--reuid", id, "--regid", id, "--clear-groups", "--inh-caps=-all", "--bounding-set=-all",
		binary_, "gateway", "--socket", socket)}
	e.cmd.Stderr = &e.log
	e.cmd.Env = os.Environ()
	e.cmd.SysProcAttr = &syscall.SysProcAttr{Pdeathsig: syscall.SIGKILL}
	if err := e.cmd.Start(); err != nil {
		return nil, err
	}
	go func() { e.cmd.Wait(); close(e.end) }()
	return e, nil
}

func (e *edge) stop(s syscall.Signal) time.Duration {
	from := time.Now()
	e.cmd.Process.Signal(s)
	<-e.end
	return time.Since(from)
}

func (e *edge) alive() error {
	select {
	case <-e.end:
		return fmt.Errorf("the edge is gone: %s", e.log.String())
	default:
		return nil
	}
}

func (e *edge) status(field string) string {
	b, _ := os.ReadFile(fmt.Sprintf("/proc/%d/status", e.cmd.Process.Pid))
	for l := range strings.Lines(string(b)) {
		if v, ok := strings.CutPrefix(l, field+":"); ok {
			return strings.TrimSpace(v)
		}
	}
	return ""
}

// mib is its resident memory.
func (e *edge) mib() float64 {
	kib, _ := strconv.Atoi(strings.TrimSuffix(e.status("VmRSS"), " kB"))
	return float64(kib) / 1024
}

// The state.

const (
	person  = "0190000000007000800000000000aaaa"
	another = "0190000000007000800000000000bbbb"
)

type world struct {
	ca           *authority
	one, two     *agent
	edge1, edge2 *edge
	gw, gw6      string
	app, slow    *app
	good         []string // instances that answer
	dead, asleep string
	in, in2, six reach
	certs        map[string]certificate
	routes       map[string]route
	lives        map[string]liveSignIn
	mu           sync.Mutex
}

func (w *world) both(changes ...change) {
	w.one.apply(changes...)
	w.two.apply(changes...)
}

func (w *world) route(host string, who any, cert string, instances ...backend) change {
	r := route{ID: newID(), Gateway: w.gw, Host: host, Who: who, Port: 8080, Backends: instances}
	if old, ok := w.routes[host]; ok {
		r.ID = old.ID
	}
	if r.Backends == nil {
		r.Backends = []backend{}
	}
	if cert != "" {
		id := w.certs[cert].ID
		r.Certificate = &id
	}
	w.routes[host] = r
	return with("Route", r.ID, r)
}

func newWorld() (*world, error) {
	w := &world{ca: newAuthority(), gw: newID(), gw6: newID(), app: &app{release: make(chan struct{})}, slow: &app{release: make(chan struct{})},
		dead: newID(), asleep: newID(), certs: map[string]certificate{}, routes: map[string]route{}, lives: map[string]liveSignIn{}}
	w.in = reach{pool: w.ca.pool, at: "127.0.0.1"}
	w.in2 = reach{pool: w.ca.pool, at: "127.0.0.2"}
	w.six = reach{pool: w.ca.pool, at: "2001:db8::1"}
	for _, n := range []string{"a.test", "b.test", "*.w.test", "in.test", "p.test", "q.test", "m.test", "n.test", "g.test", "six.test"} {
		w.certs[n] = w.ca.issue(newID(), false, n)
	}
	w.certs["r.test"] = w.ca.issue(newID(), true, "r.test")

	var err error
	if w.one, err = newAgent(filepath.Join(work, "one.sock"), "127.0.0.1", uid); err != nil {
		return nil, err
	}
	if w.two, err = newAgent(filepath.Join(work, "two.sock"), "127.0.0.2", uid); err != nil {
		return nil, err
	}
	for _, e := range []error{w.one.listen(w.gw, "127.0.0.1"), w.one.listen(w.gw6, "2001:db8::1"), w.two.listen(w.gw, "127.0.0.2"),
		w.app.serve("fd00:a::1"), w.app.serve("fd00:a::2"), w.slow.serve("fd00:a::5")} {
		if e != nil {
			return nil, e
		}
	}
	w.good = []string{newID(), newID(), newID()}
	i1, i2, slow := backend{w.good[0], "fd00:a::1"}, backend{w.good[1], "fd00:a::2"}, backend{w.good[2], "fd00:a::5"}

	changes := []change{with("Gateway", w.gw, gateway{ID: w.gw})}
	for _, c := range w.certs {
		changes = append(changes, with("Certificate", c.ID, c))
	}
	inCert := w.certs["in.test"].ID
	changes = append(changes,
		w.route("a.test", "Public", "a.test", i1, i2),
		w.route("b.test", "Public", "b.test", i1),
		w.route("r.test", "Public", "r.test", i1),
		w.route("x.w.test", "Public", "*.w.test", i1),
		w.route("s3.w.test", "Public", "*.w.test", i1),
		w.route("slow.w.test", "Public", "*.w.test", slow),
		w.route("asleep.w.test", "Public", "*.w.test", backend{w.asleep, "fd00:a::1"}),
		w.route("dead.w.test", "Public", "*.w.test", backend{w.dead, "fd00:a::dead"}),
		w.route("half.w.test", "Public", "*.w.test", backend{w.dead, "fd00:a::dead"}, i1),
		w.route("uncertified.test", "Public", "", i1),
		w.route("p.test", "SignedIn", "p.test", i1),
		w.route("q.test", "SignedIn", "q.test", i1),
		w.route("m.test", map[string]any{"Members": []string{person}}, "m.test", i1),
		w.route("n.test", map[string]any{"Members": []string{another}}, "n.test", i1),
		w.route("g.test", map[string]any{"Groups": []string{"family"}}, "g.test", i1),
		with("SignIn", w.gw, signIn{Gateway: w.gw, Host: "in.test", Certificate: &inCert, By: "Code",
			Keys: []signInKey{{2, strings.Repeat("22", 32)}, {1, strings.Repeat("11", 32)}}}),
	)
	w.both(changes...)
	six := w.route("six.test", "Public", "six.test", i1)
	r := six.item.(route)
	r.Gateway = w.gw6
	w.one.apply(with("Gateway", w.gw6, gateway{ID: w.gw6, Address: "2001:db8::1"}), with("Route", r.ID, r))
	for _, a := range []*agent{w.one, w.two} {
		a.answers(append([]string{w.dead}, w.good...)...)
		a.onEnd = w.end
	}
	return w, nil
}

// end does what the control plane does with a sign-in that ended at one gateway.
func (w *world) end(ids []string) {
	for _, id := range ids {
		w.both(with("LiveSignIn", id, nil))
	}
}

func (w *world) boot() error {
	var err error
	if w.edge1, err = start(w.one.path); err != nil {
		return err
	}
	if w.edge2, err = start(w.two.path); err != nil {
		return err
	}
	return errors.Join(w.one.serving(), w.two.serving(), w.edge1.alive())
}

func main() {
	flag.StringVar(&binary_, "edge", "", "the built ng-edge")
	flag.StringVar(&work, "work", "", "a folder for sockets")
	flag.IntVar(&uid, "uid", 0, "the user the edge runs as")
	flag.BoolVar(&figures, "figures", false, "hold rows m5 and s3 to their budgets, and not only print them")
	flag.Parse()

	confinement()
	w, err := newWorld()
	if err == nil {
		err = w.boot()
	}
	if check("two edges start from nothing, take their sockets and serve", err); err != nil {
		if w != nil && w.edge1 != nil {
			fmt.Print(w.edge1.log.String())
		}
		os.Exit(1)
	}
	w.confined()
	w.offers()
	w.proxy()
	w.sockets()
	w.changes()
	w.oneReading()
	w.http2()
	w.trusted()
	w.signIn()
	w.shares()
	w.late()
	w.refusedAtOnce()
	w.underLoad()
	w.agentGone()
	w.stops()
	w.memory()
	check("both edges are still there", errors.Join(w.edge1.alive(), w.edge2.alive()))

	for i, e := range []*edge{w.edge1, w.edge2} {
		if s := e.log.String(); strings.Contains(s, "panicked") {
			check(fmt.Sprintf("edge %d never panicked", i+1), errors.New(s))
		}
		e.stop(syscall.SIGTERM)
	}
	if failed > 0 {
		fmt.Printf("%d checks failed; what edge 1 said last:\n", failed)
		s := w.edge1.log.String()
		fmt.Println(s[max(0, len(s)-2000):])
		os.Exit(1)
	}
}
