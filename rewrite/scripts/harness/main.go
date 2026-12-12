// Command harness drives ngd from outside for the scripts beside it. It speaks only the HTTP API
// and signals, and imports nothing from the build.
//
//	harness kill-proxy -listen ADDR -upstream ADDR -token-file FILE -out FILE -err FILE -- NGD ARGS...
//	harness apply-time -addr URL -token-file FILE [-n 200]
//
// kill-proxy starts ngd with the arguments after "--" and serves the same API on -listen. Before
// it forwards any request that is not a GET, it reads the root's status figures `last` and
// `digest`, kills ngd with SIGKILL, starts it again, waits until it answers, and reads them
// again: the two must be equal. Every write the conformance runner sends, the first of each
// case included, so lands on a process started since the request before it. Each kill is one
// line on standard error. On SIGTERM it kills ngd, prints a summary line, and exits 0 only when
// every kill compared equal.
//
// apply-time makes one tenant below the root, then applies one small object to it N times in
// sequence over one connection and prints the median, the 90th percentile, the lowest and the
// highest time of an apply, from the request sent to the answer read.
package main

import (
	"bytes"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"os/exec"
	"os/signal"
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"
)

func main() {
	if len(os.Args) < 2 {
		usage()
	}
	switch os.Args[1] {
	case "kill-proxy":
		killProxy(os.Args[2:])
	case "apply-time":
		applyTime(os.Args[2:])
	default:
		usage()
	}
}

func usage() {
	fmt.Fprintln(os.Stderr, "usage: harness kill-proxy -listen ADDR -upstream ADDR -token-file FILE -out FILE -err FILE -- NGD ARGS...")
	fmt.Fprintln(os.Stderr, "       harness apply-time -addr URL -token-file FILE [-n 200]")
	os.Exit(2)
}

func readToken(path string) string {
	b, err := os.ReadFile(path)
	if err != nil {
		fmt.Fprintln(os.Stderr, "harness:", err)
		os.Exit(2)
	}
	return strings.TrimSpace(string(b))
}

// figures are the root's status figures that a kill must leave as they were.
type figures struct {
	last   string
	digest string
}

func (f figures) String() string { return fmt.Sprintf("last %s digest %.16s", f.last, f.digest) }

func status(c *http.Client, base, token string) (figures, error) {
	req, _ := http.NewRequest("GET", base+"/v1/status", nil)
	req.Header.Set("Authorization", "Bearer "+token)
	rep, err := c.Do(req)
	if err != nil {
		return figures{}, err
	}
	defer rep.Body.Close()
	body, _ := io.ReadAll(rep.Body)
	if rep.StatusCode != 200 {
		return figures{}, fmt.Errorf("status %d: %s", rep.StatusCode, bytes.TrimSpace(body))
	}
	var list []struct {
		Name  string `json:"name"`
		Value any    `json:"value"`
	}
	if err := json.Unmarshal(body, &list); err != nil {
		return figures{}, fmt.Errorf("the status figures: %v", err)
	}
	var f figures
	for _, x := range list {
		switch x.Name {
		case "last":
			f.last = fmt.Sprint(x.Value)
		case "digest":
			f.digest = fmt.Sprint(x.Value)
		}
	}
	if f.last == "" || f.digest == "" {
		return figures{}, fmt.Errorf("the status has no last or no digest: %s", bytes.TrimSpace(body))
	}
	return f, nil
}

type proxy struct {
	mu       sync.Mutex
	argv     []string
	out, err *os.File
	cmd      *exec.Cmd
	exited   chan struct{}
	base     string
	token    string
	client   *http.Client
	fwd      *httputil.ReverseProxy
	kills    int
	equal    int
	differ   int
	faults   int
	restarts []time.Duration
}

func (p *proxy) start() error {
	cmd := exec.Command(p.argv[0], p.argv[1:]...)
	cmd.Stdout, cmd.Stderr = p.out, p.err
	if err := cmd.Start(); err != nil {
		return err
	}
	exited := make(chan struct{})
	go func() { cmd.Wait(); close(exited) }()
	p.cmd, p.exited = cmd, exited
	for deadline := time.Now().Add(60 * time.Second); time.Now().Before(deadline); {
		select {
		case <-exited:
			return fmt.Errorf("ngd exited: %v", cmd.ProcessState)
		default:
		}
		if _, err := status(p.client, p.base, p.token); err == nil {
			return nil
		}
		time.Sleep(20 * time.Millisecond)
	}
	return errors.New("ngd did not answer within 60 s")
}

// kill stops the ngd this process started with SIGKILL and waits until it has exited.
func (p *proxy) kill() {
	if p.cmd == nil || p.cmd.Process == nil {
		return
	}
	p.cmd.Process.Signal(syscall.SIGKILL)
	select {
	case <-p.exited:
	case <-time.After(10 * time.Second):
		fmt.Fprintln(os.Stderr, "harness: ngd did not exit 10 s after SIGKILL")
	}
	p.cmd = nil
}

func (p *proxy) killAndCompare(why string) {
	p.kills++
	before, err := status(p.client, p.base, p.token)
	if err != nil {
		p.faults++
		fmt.Fprintf(os.Stderr, "kill %d before %s: FAULT: the status before the kill: %v\n", p.kills, why, err)
		return
	}
	t0 := time.Now()
	p.kill()
	if err := p.start(); err != nil {
		p.faults++
		fmt.Fprintf(os.Stderr, "kill %d before %s: FAULT: the start after the kill: %v\n", p.kills, why, err)
		return
	}
	took := time.Since(t0)
	p.restarts = append(p.restarts, took)
	after, err := status(p.client, p.base, p.token)
	if err != nil {
		p.faults++
		fmt.Fprintf(os.Stderr, "kill %d before %s: FAULT: the status after the start: %v\n", p.kills, why, err)
		return
	}
	verdict := "equal"
	if before != after {
		verdict = "DIFFER"
		p.differ++
	} else {
		p.equal++
	}
	fmt.Fprintf(os.Stderr, "kill %d before %s: %s -> %s: %s (%d ms)\n", p.kills, why, before, after, verdict, took.Milliseconds())
}

func (p *proxy) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if r.Method != http.MethodGet {
		p.killAndCompare(r.Method + " " + r.URL.Path)
	}
	p.fwd.ServeHTTP(w, r)
}

func (p *proxy) summary() string {
	d := slices.Clone(p.restarts)
	slices.Sort(d)
	med, max := time.Duration(0), time.Duration(0)
	if len(d) > 0 {
		med, max = d[len(d)/2], d[len(d)-1]
	}
	return fmt.Sprintf("kill-proxy: %d kills, %d equal, %d differ, %d faults; a start after a kill took %d ms at the median, %d ms at most",
		p.kills, p.equal, p.differ, p.faults, med.Milliseconds(), max.Milliseconds())
}

func killProxy(args []string) {
	fs := flag.NewFlagSet("kill-proxy", flag.ExitOnError)
	listen := fs.String("listen", "", "the address to serve on")
	upstream := fs.String("upstream", "", "the address ngd listens on, as its --listen says")
	tokenFile := fs.String("token-file", "", "a file holding a root token")
	outPath := fs.String("out", "", "ngd's standard output, appended")
	errPath := fs.String("err", "", "ngd's standard error, appended")
	fs.Parse(args)
	argv := fs.Args()
	if *listen == "" || *upstream == "" || *tokenFile == "" || *outPath == "" || *errPath == "" || len(argv) == 0 {
		usage()
	}
	open := func(path string) *os.File {
		f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
		if err != nil {
			fmt.Fprintln(os.Stderr, "harness:", err)
			os.Exit(2)
		}
		return f
	}
	target, err := url.Parse("http://" + *upstream)
	if err != nil {
		fmt.Fprintln(os.Stderr, "harness:", err)
		os.Exit(2)
	}
	// No connection outlives a kill: each request to ngd opens its own.
	tr := &http.Transport{DisableKeepAlives: true}
	fwd := httputil.NewSingleHostReverseProxy(target)
	fwd.Transport = tr
	p := &proxy{
		argv: argv, out: open(*outPath), err: open(*errPath),
		base: "http://" + *upstream, token: readToken(*tokenFile),
		client: &http.Client{Timeout: 10 * time.Second, Transport: tr}, fwd: fwd,
	}
	if err := p.start(); err != nil {
		fmt.Fprintln(os.Stderr, "harness:", err)
		os.Exit(1)
	}
	srv := &http.Server{Addr: *listen, Handler: p}
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGTERM, syscall.SIGINT)
	go func() {
		<-stop
		p.mu.Lock()
		p.kill()
		fmt.Println(p.summary())
		if p.differ == 0 && p.faults == 0 {
			os.Exit(0)
		}
		os.Exit(1)
	}()
	fmt.Printf("kill-proxy: listening on %s, ngd on %s\n", *listen, *upstream)
	if err := srv.ListenAndServe(); err != nil {
		p.kill()
		fmt.Fprintln(os.Stderr, "harness:", err)
		os.Exit(1)
	}
}

func applyTime(args []string) {
	fs := flag.NewFlagSet("apply-time", flag.ExitOnError)
	addr := fs.String("addr", "", "ngd's base address, http://IP:PORT")
	tokenFile := fs.String("token-file", "", "a file holding a root token")
	n := fs.Int("n", 200, "how many applies")
	fs.Parse(args)
	if *addr == "" || *tokenFile == "" || *n < 1 {
		usage()
	}
	token := readToken(*tokenFile)
	c := &http.Client{Timeout: 30 * time.Second}
	post := func(body string) (time.Duration, error) {
		req, _ := http.NewRequest("POST", strings.TrimSuffix(*addr, "/")+"/v1/apply", strings.NewReader(body))
		req.Header.Set("Authorization", "Bearer "+token)
		req.Header.Set("Content-Type", "application/json")
		t0 := time.Now()
		rep, err := c.Do(req)
		if err != nil {
			return 0, err
		}
		b, _ := io.ReadAll(rep.Body)
		rep.Body.Close()
		took := time.Since(t0)
		if rep.StatusCode != 200 {
			return 0, fmt.Errorf("status %d: %s", rep.StatusCode, bytes.TrimSpace(b))
		}
		return took, nil
	}
	var rb [3]byte
	rand.Read(rb[:])
	tenant := "time-" + hex.EncodeToString(rb[:])
	if _, err := post(fmt.Sprintf(`{"tenant":"root","changeset":{"changes":[{"op":"put","kind":"tenant","name":%q,"fields":{}}]}}`, tenant)); err != nil {
		fmt.Fprintln(os.Stderr, "harness: the tenant:", err)
		os.Exit(1)
	}
	times := make([]time.Duration, 0, *n)
	for i := 0; i < *n; i++ {
		body := fmt.Sprintf(`{"tenant":"root/%s","changeset":{"changes":[{"op":"put","kind":"workload","name":"w%d","fields":{"image":"docker.io/library/busybox:1.37"}}]}}`, tenant, i)
		took, err := post(body)
		if err != nil {
			fmt.Fprintf(os.Stderr, "harness: apply %d: %v\n", i+1, err)
			os.Exit(1)
		}
		times = append(times, took)
	}
	slices.Sort(times)
	us := func(d time.Duration) float64 { return float64(d.Microseconds()) / 1000 }
	fmt.Printf("apply-time: %d applies of one object in sequence: median %.2f ms, 90th percentile %.2f ms, lowest %.2f ms, highest %.2f ms\n",
		*n, us(times[len(times)/2]), us(times[len(times)*9/10]), us(times[0]), us(times[len(times)-1]))
}
