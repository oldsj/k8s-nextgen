// Command harness drives ngd from outside for the scripts beside it. It speaks only the HTTP API
// and signals, and imports nothing from the build.
//
//	harness kill-proxy -listen ADDR -upstream ADDR -token-file FILE -out FILE -err FILE -store DIR -ngstore NGSTORE -- NGD ARGS...
//	harness apply-time -addr URL -token-file FILE [-n 200]
//	harness apply-load -addr URL -token-file FILE [-clients 1] [-seconds 10] [-count 0] [-tokens FILE]
//	harness read-time -addr URL -token-file FILE [-objects 1000] [-n 1000] [-lists 20]
//	harness fair -addr IP:PORT -pin PIN -people FILE [-node FAKENODE] [-seconds 8]   (fair.go)
//	harness start -addr URL -token-file FILE -out FILE -err FILE -- SERVER ARGS...
//
// kill-proxy starts ngd with the arguments after "--" and serves the same API on -listen. Before
// it forwards any request that is not a GET, it reads the root's status figures `last` and
// `digest`, kills ngd with SIGKILL, starts it again, waits until it answers, and reads them
// again: the two must be equal. Every write the conformance runner sends, the first of each
// case included, so lands on a process started since the request before it. A controller of ngd's
// own may write between the two reads: when `last` went on, the kill counts as moved, and ngd is
// killed again until one compares equal, 20 times at most. `last` gone back, or another digest at
// the same `last`, is a difference at once.
//
// What was written since could hide an entry that was lost, so every kill, moved or not, compares
// the log too. While ngd is dead, `ngstore chain` reads from its store the log's chain at the
// `last` that was shown: a hash over that entry and all before it. It must be there, and at the
// next kill, after a start and whatever was written since, it must be the same.
//
// Each kill is one line on standard error. On SIGTERM it kills ngd, compares the log once more,
// prints a summary line, and exits 0 only when every request had a kill that compared equal and
// none differed.
//
// apply-time makes one tenant below the root, then applies one small object to it N times in
// sequence over one connection and prints the median, the 90th percentile, the lowest and the
// highest time of an apply, from the request sent to the answer read.
//
// apply-load runs N clients at once, each over its own connection, with its own token from
// -tokens (one a line; the root token for all when it is not given) and its own tenant below
// the root, made before the clock starts. Each applies one small object at a time, a new name
// each time, until -seconds have passed or -count applies were answered in all. It prints the
// applies a second and the median and 99th percentile of an apply, and counts the refusals by
// status apart; a refusal is not counted as an apply.
//
// read-time makes one tenant, applies -objects objects to it in changesets of 50, then reads one
// object by name -n times in sequence, a different name each time, and lists the tenant's
// objects -lists times, and prints the median and 90th percentile of each and how many objects
// a list held.
//
// start starts a server with the arguments after "--", in a session of its own so it outlives
// this command, and asks GET /v1/status every 2 ms until it answers 200. It prints the server's
// process id and the time from the exec to that first good answer, and leaves it running.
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
	case "apply-load":
		applyLoad(os.Args[2:])
	case "read-time":
		readTime(os.Args[2:])
	case "fair":
		runFair(os.Args[2:])
	case "start":
		startServer(os.Args[2:])
	default:
		usage()
	}
}

func usage() {
	fmt.Fprintln(os.Stderr, "usage: harness kill-proxy -listen ADDR -upstream ADDR -token-file FILE -out FILE -err FILE -store DIR -ngstore NGSTORE -- NGD ARGS...")
	fmt.Fprintln(os.Stderr, "       harness apply-time -addr URL -token-file FILE [-n 200]")
	fmt.Fprintln(os.Stderr, "       harness apply-load -addr URL -token-file FILE [-clients 1] [-seconds 10] [-count 0] [-tokens FILE]")
	fmt.Fprintln(os.Stderr, "       harness read-time -addr URL -token-file FILE [-objects 1000] [-n 1000] [-lists 20]")
	fmt.Fprintln(os.Stderr, "       harness fair -addr IP:PORT -pin PIN -people FILE [-node FAKENODE] [-seconds 8]")
	fmt.Fprintln(os.Stderr, "       harness start -addr URL -token-file FILE -out FILE -err FILE -- SERVER ARGS...")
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
	req, _ := http.NewRequest("GET", base+"/v1/status?digest=1", nil)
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
	moved    int
	differ   int
	faults   int
	restarts []time.Duration
	// The store's folder, and the program that reads its log.
	store, ngstore string
	// The newest index shown before a kill, and the log's chain there while ngd was dead.
	shown, chain string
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

// wentOn says whether an index, "1.13", is after another.
func wentOn(from, to string) bool {
	var a, b [2]uint64
	if _, err := fmt.Sscanf(from, "%d.%d", &a[0], &a[1]); err != nil {
		return false
	}
	if _, err := fmt.Sscanf(to, "%d.%d", &b[0], &b[1]); err != nil {
		return false
	}
	return slices.Compare(a[:], b[:]) < 0
}

// chainAt is the log's chain at an index, "1.13", read from the store of an ngd that is dead.
func (p *proxy) chainAt(index string) (string, error) {
	_, at, _ := strings.Cut(index, ".")
	out, err := exec.Command(p.ngstore, "chain", "--dir", p.store, "--at", at).CombinedOutput()
	if err != nil {
		return "", fmt.Errorf("%s", bytes.TrimSpace(out))
	}
	return strings.TrimSpace(string(out)), nil
}

// lost says what the log of the dead ngd no longer holds of what was shown before the last kill, or
// nothing.
func (p *proxy) lost() string {
	if p.shown == "" {
		return ""
	}
	switch chain, err := p.chainAt(p.shown); {
	case err != nil:
		return fmt.Sprintf("the log up to %s, shown before the last kill, is gone: %v", p.shown, err)
	case chain != p.chain:
		return fmt.Sprintf("the log up to %s, shown before the last kill, is another: chain %.16s -> %.16s", p.shown, p.chain, chain)
	}
	return ""
}

// killUntilEqual kills ngd until a kill during which no controller wrote has compared.
func (p *proxy) killUntilEqual(why string) {
	for try := 1; p.killAndCompare(why, try == 20); try++ {
	}
}

// killAndCompare says whether to kill again: something was written meanwhile, and this was not the
// last try.
func (p *proxy) killAndCompare(why string, last bool) bool {
	p.kills++
	before, err := status(p.client, p.base, p.token)
	if err != nil {
		p.faults++
		fmt.Fprintf(os.Stderr, "kill %d before %s: FAULT: the status before the kill: %v\n", p.kills, why, err)
		return false
	}
	p.kill()
	lost := p.lost()
	chain, err := p.chainAt(before.last)
	if err != nil && lost == "" {
		lost = fmt.Sprintf("the log does not hold %s, just shown: %v", before.last, err)
	}
	p.shown, p.chain = before.last, chain
	if err != nil {
		p.shown = ""
	}
	if lost != "" {
		p.differ++
		fmt.Fprintf(os.Stderr, "kill %d before %s: DIFFER: %s\n", p.kills, why, lost)
	}
	t0 := time.Now()
	if err := p.start(); err != nil {
		p.faults++
		fmt.Fprintf(os.Stderr, "kill %d before %s: FAULT: the start after the kill: %v\n", p.kills, why, err)
		return false
	}
	took := time.Since(t0)
	p.restarts = append(p.restarts, took)
	after, err := status(p.client, p.base, p.token)
	if err != nil {
		p.faults++
		fmt.Fprintf(os.Stderr, "kill %d before %s: FAULT: the status after the start: %v\n", p.kills, why, err)
		return false
	}
	verdict, again := "equal", false
	switch {
	case before == after:
		p.equal++
	case wentOn(before.last, after.last) && !last:
		verdict, again = "moved", true
		p.moved++
	default:
		verdict = "DIFFER"
		p.differ++
	}
	fmt.Fprintf(os.Stderr, "kill %d before %s: %s -> %s: %s (%d ms)\n", p.kills, why, before, after, verdict, took.Milliseconds())
	return again
}

func (p *proxy) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if r.Method != http.MethodGet {
		p.killUntilEqual(r.Method + " " + r.URL.Path)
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
	return fmt.Sprintf("kill-proxy: %d kills, %d equal, %d moved, %d differ, %d faults; a start after a kill took %d ms at the median, %d ms at most",
		p.kills, p.equal, p.moved, p.differ, p.faults, med.Milliseconds(), max.Milliseconds())
}

func killProxy(args []string) {
	fs := flag.NewFlagSet("kill-proxy", flag.ExitOnError)
	listen := fs.String("listen", "", "the address to serve on")
	upstream := fs.String("upstream", "", "the address ngd listens on, as its --listen says")
	tokenFile := fs.String("token-file", "", "a file holding a root token")
	outPath := fs.String("out", "", "ngd's standard output, appended")
	errPath := fs.String("err", "", "ngd's standard error, appended")
	store := fs.String("store", "", "the folder of ngd's store")
	ngstore := fs.String("ngstore", "", "the program ngstore, which reads the log of a dead ngd")
	fs.Parse(args)
	argv := fs.Args()
	if *listen == "" || *upstream == "" || *tokenFile == "" || *outPath == "" || *errPath == "" || *store == "" || *ngstore == "" || len(argv) == 0 {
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
		store: *store, ngstore: *ngstore,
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
		if lost := p.lost(); lost != "" {
			p.differ++
			fmt.Fprintf(os.Stderr, "the end: DIFFER: %s\n", lost)
		}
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

// call sends one request and reads the whole answer. It returns the time from the request sent
// to the answer read, the status and the body.
func call(c *http.Client, method, url, token, body string) (time.Duration, int, []byte, error) {
	var rd io.Reader
	if body != "" {
		rd = strings.NewReader(body)
	}
	req, _ := http.NewRequest(method, url, rd)
	req.Header.Set("Authorization", "Bearer "+token)
	if body != "" {
		req.Header.Set("Content-Type", "application/json")
	}
	t0 := time.Now()
	rep, err := c.Do(req)
	if err != nil {
		return 0, 0, nil, err
	}
	b, err := io.ReadAll(rep.Body)
	rep.Body.Close()
	return time.Since(t0), rep.StatusCode, b, err
}

func randName(prefix string) string {
	var rb [3]byte
	rand.Read(rb[:])
	return prefix + "-" + hex.EncodeToString(rb[:])
}

func ms(d time.Duration) float64 { return float64(d.Microseconds()) / 1000 }

// pct is the p-th percentile of sorted times.
func pct(sorted []time.Duration, p int) time.Duration {
	if len(sorted) == 0 {
		return 0
	}
	i := len(sorted) * p / 100
	if i >= len(sorted) {
		i = len(sorted) - 1
	}
	return sorted[i]
}

func makeTenant(c *http.Client, base, token, name string) error {
	_, st, b, err := call(c, "POST", base+"/v1/apply", token,
		fmt.Sprintf(`{"tenant":"root","changeset":{"changes":[{"op":"put","kind":"tenant","name":%q,"fields":{}}]}}`, name))
	if err == nil && st != 200 {
		err = fmt.Errorf("status %d: %s", st, bytes.TrimSpace(b))
	}
	return err
}

func workload(tenant, name string) string {
	return fmt.Sprintf(`{"tenant":"root/%s","changeset":{"changes":[{"op":"put","kind":"workload","name":%q,"fields":{"image":"docker.io/library/busybox:1.37"}}]}}`, tenant, name)
}

func applyLoad(args []string) {
	fs := flag.NewFlagSet("apply-load", flag.ExitOnError)
	addr := fs.String("addr", "", "the server's base address, http://IP:PORT")
	tokenFile := fs.String("token-file", "", "a file holding a root token")
	tokensFile := fs.String("tokens", "", "a file of root tokens, one a line: client k takes line k")
	clients := fs.Int("clients", 1, "clients at once")
	seconds := fs.Float64("seconds", 10, "how long to run")
	count := fs.Int("count", 0, "stop after this many applies in all (0: run for -seconds)")
	fs.Parse(args)
	if *addr == "" || *tokenFile == "" || *clients < 1 {
		usage()
	}
	base := strings.TrimSuffix(*addr, "/")
	root := readToken(*tokenFile)
	tokens := []string{root}
	if *tokensFile != "" {
		b, err := os.ReadFile(*tokensFile)
		if err != nil {
			fmt.Fprintln(os.Stderr, "harness:", err)
			os.Exit(2)
		}
		tokens = strings.Fields(string(b))
	}
	run := randName("load")
	type client struct {
		c       *http.Client
		token   string
		tenant  string
		times   []time.Duration
		refused map[int]int
		err     error
	}
	cs := make([]*client, *clients)
	for k := range cs {
		cs[k] = &client{c: &http.Client{Timeout: 60 * time.Second, Transport: &http.Transport{MaxIdleConnsPerHost: 1}},
			token: tokens[k%len(tokens)], tenant: fmt.Sprintf("%s-%d", run, k), refused: map[int]int{}}
		if err := makeTenant(cs[k].c, base, root, cs[k].tenant); err != nil {
			fmt.Fprintf(os.Stderr, "harness: the tenant of client %d: %v\n", k, err)
			os.Exit(1)
		}
	}
	var left atomicCount
	left.n = int64(*count)
	start := time.Now()
	stop := start.Add(time.Duration(*seconds * float64(time.Second)))
	var wg sync.WaitGroup
	for _, cl := range cs {
		wg.Add(1)
		go func(cl *client) {
			defer wg.Done()
			for i := 0; ; i++ {
				if *count > 0 && !left.take() || *count == 0 && time.Now().After(stop) {
					return
				}
				took, st, _, err := call(cl.c, "POST", base+"/v1/apply", cl.token, workload(cl.tenant, fmt.Sprintf("w%d", i)))
				if err != nil {
					cl.err = err
					return
				}
				if st != 200 {
					cl.refused[st]++
					continue
				}
				cl.times = append(cl.times, took)
			}
		}(cl)
	}
	wg.Wait()
	wall := time.Since(start)
	var all []time.Duration
	refused := map[int]int{}
	for k, cl := range cs {
		if cl.err != nil {
			fmt.Fprintf(os.Stderr, "harness: client %d: %v\n", k, cl.err)
			os.Exit(1)
		}
		all = append(all, cl.times...)
		for st, n := range cl.refused {
			refused[st] += n
		}
	}
	slices.Sort(all)
	ref := "none"
	if len(refused) > 0 {
		var parts []string
		for st, n := range refused {
			parts = append(parts, fmt.Sprintf("%d with status %d", n, st))
		}
		slices.Sort(parts)
		ref = strings.Join(parts, ", ")
	}
	fmt.Printf("apply-load: %d clients, %.1f s: %d applies, %.0f a second, median %.2f ms, 99th percentile %.2f ms; refused: %s\n",
		*clients, wall.Seconds(), len(all), float64(len(all))/wall.Seconds(), ms(pct(all, 50)), ms(pct(all, 99)), ref)
}

// atomicCount hands out at most n takes.
type atomicCount struct {
	mu sync.Mutex
	n  int64
}

func (a *atomicCount) take() bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.n <= 0 {
		return false
	}
	a.n--
	return true
}

func readTime(args []string) {
	fs := flag.NewFlagSet("read-time", flag.ExitOnError)
	addr := fs.String("addr", "", "the server's base address, http://IP:PORT")
	tokenFile := fs.String("token-file", "", "a file holding a root token")
	objects := fs.Int("objects", 1000, "objects to make and list")
	n := fs.Int("n", 1000, "reads of one object by name")
	lists := fs.Int("lists", 20, "lists of the tenant's objects")
	fs.Parse(args)
	if *addr == "" || *tokenFile == "" || *objects < 1 || *n < 1 || *lists < 1 {
		usage()
	}
	base := strings.TrimSuffix(*addr, "/")
	token := readToken(*tokenFile)
	c := &http.Client{Timeout: 60 * time.Second}
	tenant := randName("read")
	if err := makeTenant(c, base, token, tenant); err != nil {
		fmt.Fprintln(os.Stderr, "harness: the tenant:", err)
		os.Exit(1)
	}
	for i := 0; i < *objects; i += 50 {
		var ch []string
		for j := i; j < i+50 && j < *objects; j++ {
			ch = append(ch, fmt.Sprintf(`{"op":"put","kind":"workload","name":"r%d","fields":{"image":"docker.io/library/busybox:1.37"}}`, j))
		}
		body := fmt.Sprintf(`{"tenant":"root/%s","changeset":{"changes":[%s]}}`, tenant, strings.Join(ch, ","))
		if _, st, b, err := call(c, "POST", base+"/v1/apply", token, body); err != nil || st != 200 {
			fmt.Fprintf(os.Stderr, "harness: objects from %d: %v %d %s\n", i, err, st, bytes.TrimSpace(b))
			os.Exit(1)
		}
	}
	one := make([]time.Duration, 0, *n)
	for i := 0; i < *n; i++ {
		u := fmt.Sprintf("%s/v1/object?tenant=%s&kind=workload&name=r%d", base, url.QueryEscape("root/"+tenant), i%*objects)
		took, st, b, err := call(c, "GET", u, token, "")
		if err != nil || st != 200 {
			fmt.Fprintf(os.Stderr, "harness: read %d: %v %d %s\n", i, err, st, bytes.TrimSpace(b))
			os.Exit(1)
		}
		one = append(one, took)
	}
	listed, size := 0, 0
	lt := make([]time.Duration, 0, *lists)
	for i := 0; i < *lists; i++ {
		u := fmt.Sprintf("%s/v1/objects?tenant=%s&kind=workload", base, url.QueryEscape("root/"+tenant))
		took, st, b, err := call(c, "GET", u, token, "")
		if err != nil || st != 200 {
			fmt.Fprintf(os.Stderr, "harness: list %d: %v %d %.200s\n", i, err, st, bytes.TrimSpace(b))
			os.Exit(1)
		}
		var objs []json.RawMessage
		if err := json.Unmarshal(b, &objs); err != nil {
			var wrapped struct {
				Objects []json.RawMessage `json:"objects"`
			}
			if err := json.Unmarshal(b, &wrapped); err != nil {
				fmt.Fprintf(os.Stderr, "harness: list %d: not a list: %.200s\n", i, b)
				os.Exit(1)
			}
			objs = wrapped.Objects
		}
		listed, size = len(objs), len(b)
		lt = append(lt, took)
	}
	slices.Sort(one)
	slices.Sort(lt)
	fmt.Printf("read-time: one object by name, %d reads: median %.2f ms, 90th percentile %.2f ms; a list of %d objects (%d bytes), %d lists: median %.2f ms, 90th percentile %.2f ms\n",
		*n, ms(pct(one, 50)), ms(pct(one, 90)), listed, size, *lists, ms(pct(lt, 50)), ms(pct(lt, 90)))
}

func startServer(args []string) {
	fs := flag.NewFlagSet("start", flag.ExitOnError)
	addr := fs.String("addr", "", "the server's base address, http://IP:PORT")
	tokenFile := fs.String("token-file", "", "a file holding a root token")
	outPath := fs.String("out", "", "the server's standard output, appended")
	errPath := fs.String("err", "", "the server's standard error, appended")
	fs.Parse(args)
	argv := fs.Args()
	if *addr == "" || *tokenFile == "" || *outPath == "" || *errPath == "" || len(argv) == 0 {
		usage()
	}
	token := readToken(*tokenFile)
	open := func(path string) *os.File {
		f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
		if err != nil {
			fmt.Fprintln(os.Stderr, "harness:", err)
			os.Exit(2)
		}
		return f
	}
	cmd := exec.Command(argv[0], argv[1:]...)
	cmd.Stdout, cmd.Stderr = open(*outPath), open(*errPath)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	c := &http.Client{Timeout: 2 * time.Second, Transport: &http.Transport{DisableKeepAlives: true}}
	t0 := time.Now()
	if err := cmd.Start(); err != nil {
		fmt.Fprintln(os.Stderr, "harness:", err)
		os.Exit(1)
	}
	exited := make(chan struct{})
	go func() { cmd.Wait(); close(exited) }()
	u := strings.TrimSuffix(*addr, "/") + "/v1/status"
	for time.Since(t0) < 120*time.Second {
		select {
		case <-exited:
			fmt.Fprintf(os.Stderr, "harness: the server exited: %v\n", cmd.ProcessState)
			os.Exit(1)
		default:
		}
		if _, st, _, err := call(c, "GET", u, token, ""); err == nil && st == 200 {
			fmt.Printf("start: pid %d, first good answer %.1f ms after the exec\n", cmd.Process.Pid, ms(time.Since(t0)))
			os.Exit(0)
		}
		time.Sleep(2 * time.Millisecond)
	}
	cmd.Process.Signal(syscall.SIGKILL)
	fmt.Fprintln(os.Stderr, "harness: no good answer within 120 s")
	os.Exit(1)
}
