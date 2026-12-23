package main

// The command fair, for scripts/fair.sh: what one tenant's load does to another's (ADR 0022).
//
//	harness fair -addr IP:PORT -pin PIN -people FILE [-node FAKENODE] [-seconds 8]
//
// It speaks the API over TLS, as `ngd` ships. FILE has a line `NAME TOKEN` for each person that
// scripts/fair.sh made; a name is TENANT-N, and the tenant is made here.
//
// A small apply is one object of the tenant `quiet`, sent again and again by one client. Beside a
// load it is judged by how many entries the log gained from just before it was sent to its own,
// that one counted: a time depends on the disk, and this does not. The index is read by a request
// of its own first, so an entry that commits between the two is counted too, never missed.

import (
	"bufio"
	"bytes"
	"crypto/sha512"
	"crypto/tls"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const (
	clients = 32   // of each load
	many    = 1000 // the objects of a large changeset, and of a list
	spread  = 256  // the child tenants one tenant writes from
	most    = 3    // entries from a small apply's sending to its own, at most
	inHand  = 5    // requests of one actor the server takes before it reads a sixth's body
)

type person struct{ name, token string }

type fair struct {
	base    string
	people  map[string][]person // by tenant
	client  *http.Client
	failed  bool
	seconds time.Duration
	last    int           // the newest index seen
	ended   atomic.Int64  // the reads of a load that the store ended, to cut its own log
	alone   time.Duration // the small apply's median with nothing beside it
	asked   string        // the changeset of the workloads that are asked about
}

func (f *fair) judge(ok bool, what string, args ...any) {
	word := "ok   "
	if !ok {
		word, f.failed = "FAIL ", true
	}
	fmt.Printf("%s %s\n", word, fmt.Sprintf(what, args...))
}

func fatal(err error) {
	if err != nil {
		fmt.Fprintln(os.Stderr, "harness:", err)
		os.Exit(1)
	}
}

func pinned(pin string) *tls.Config {
	return &tls.Config{MinVersion: tls.VersionTLS13, CurvePreferences: []tls.CurveID{0x11ed}, ServerName: "control-plane.nextgen.invalid",
		NextProtos: []string{"http/1.1"}, InsecureSkipVerify: true, // the pin decides, below
		VerifyConnection: func(cs tls.ConnectionState) error {
			if n := len(cs.PeerCertificates); n != 2 || fmt.Sprintf("sha384:%x", sha512.Sum384(cs.PeerCertificates[1].RawSubjectPublicKeyInfo)) != pin {
				return errors.New("this is not the ngd it was given")
			}
			return nil
		}}
}

// ask is one request that must be answered 200.
func (f *fair) ask(who person, method, path, body string) ([]byte, time.Duration) {
	took, status, b, err := call(f.client, method, f.base+path, who.token, body)
	if err == nil && status != 200 {
		err = fmt.Errorf("%s %s as %s: %d %.300s", method, path, who.name, status, b)
	}
	fatal(err)
	return b, took
}

func (f *fair) root() person { return f.people["root"][0] }

// figure is one of the cluster's own figures, as a number: an index is read without its generation.
func (f *fair) figure(name string) int {
	b, _ := f.ask(f.root(), "GET", "/v1/status", "")
	var all []struct{ Name, Value string }
	fatal(json.Unmarshal(b, &all))
	for _, x := range all {
		if x.Name == name {
			n, err := strconv.Atoi(strings.TrimPrefix(x.Value, "1."))
			fatal(err)
			return n
		}
	}
	fatal(fmt.Errorf("the status has no %s", name))
	return 0
}

// index is the newest index now.
func (f *fair) index() int {
	b, _ := f.ask(f.root(), "GET", fmt.Sprintf("/v1/decisions?tenant=root&from=%d", f.last), "")
	var answer struct{ Index string }
	fatal(json.Unmarshal(b, &answer))
	n, err := strconv.Atoi(strings.TrimPrefix(answer.Index, "1."))
	fatal(err)
	f.last = n
	return n
}

// notes is a changeset of n objects of the kind note, which this makes: as many fields as a
// workload has, and nothing acts on one.
func notes(tenant, prefix string, n, value int) string {
	var b strings.Builder
	fmt.Fprintf(&b, `{"tenant":"root/%s","changeset":{"changes":[`, tenant)
	for i := range n {
		if i > 0 {
			b.WriteByte(',')
		}
		fmt.Fprintf(&b, `{"op":"put","kind":"note","name":"%s-%d","fields":{"f1":"%d"}}`, prefix, i, value)
	}
	b.WriteString("]}}")
	return b.String()
}

func (f *fair) setUp() {
	var changes, fields []string
	for i := range 18 {
		fields = append(fields, fmt.Sprintf(`{"id":%d,"name":"f%d","type":{"base":"string"},"default":"as it was"}`, i+1, i+1))
	}
	changes = append(changes, fmt.Sprintf(`{"op":"put","kind":"kind","name":"note","fields":{"class":"declared","fields":[%s]}}`, strings.Join(fields, ",")))
	put := func(name string) string {
		return fmt.Sprintf(`{"op":"put","kind":"tenant","name":%q,"fields":{}}`, name)
	}
	for t := range f.people {
		if t != "root" {
			changes = append(changes, put(t))
		}
	}
	send := func(tenant string, changes []string) {
		f.ask(f.root(), "POST", "/v1/apply", fmt.Sprintf(`{"tenant":%q,"changeset":{"changes":[%s]}}`, tenant, strings.Join(changes, ",")))
	}
	send("root", changes)
	children := make([]string, spread)
	for i := range children {
		children[i] = put(fmt.Sprintf("c%d", i))
	}
	send("root/wide", children)
	for _, t := range []string{"listed", "third"} {
		f.ask(f.root(), "POST", "/v1/apply", notes(t, "n", many, 0))
	}
	// Workloads that no node takes: each has a problem, an outcome that is not decided, and
	// controllers that wait.
	var wide []string
	for i := range many {
		wide = append(wide, fmt.Sprintf(`{"op":"put","kind":"workload","name":"w%d","fields":{"image":"example.test/wide:1","memory":"64Gi"}}`, i))
	}
	b, _ := f.ask(f.root(), "POST", "/v1/apply", fmt.Sprintf(`{"tenant":"root/asker","changeset":{"changes":[%s]}}`, strings.Join(wide, ",")))
	var made struct{ Changeset string }
	fatal(json.Unmarshal(b, &made))
	f.asked = made.Changeset
	for began := time.Now(); ; time.Sleep(200 * time.Millisecond) {
		b, took := f.ask(f.people["asker"][0], "GET", "/v1/problems?tenant=root/asker", "")
		if n := bytes.Count(b, []byte(`"code":"R0120"`)); n == many {
			fmt.Printf("      %d workloads were decided about in %.1f s; one page of their problems takes %.1f ms\n", many, time.Since(began).Seconds(), ms(took))
			break
		} else if time.Since(began) > time.Minute {
			fatal(fmt.Errorf("%d of %d workloads have a problem after a minute", n, many))
		}
	}
}

// small sends the small apply until the time is up, 200 times at most, and gives its times, sorted,
// and the most entries of one.
func (f *fair) small(name string) ([]time.Duration, int) {
	who := f.people["quiet"][0]
	var times []time.Duration
	entries := 0
	for until := time.Now().Add(f.seconds); time.Now().Before(until) && len(times) < 200; {
		before := f.index()
		b, took := f.ask(who, "POST", "/v1/apply", notes("quiet", "small", 1, int(time.Now().UnixNano())))
		var answer struct{ Index string }
		fatal(json.Unmarshal(b, &answer))
		own, err := strconv.Atoi(strings.TrimPrefix(answer.Index, "1."))
		fatal(err)
		times, entries = append(times, took), max(entries, own-before)
	}
	slices.Sort(times)
	fmt.Printf("      | %-34s | %4d | %8.1f | %8.1f | %3d |\n", name, len(times), ms(pct(times, 50)), ms(times[len(times)-1]), entries)
	return times, entries
}

// load is so many clients that each send again as soon as they are answered. `next` is client k's
// i-th request, and each must be answered with `want`.
type load struct {
	people []person
	n      int
	want   int
	next   func(k, i int) (method, path, body string)
}

// beside runs loads while `during` runs, and gives how many answers they had, and in what time.
func (f *fair) beside(loads []load, during func()) (int, time.Duration) {
	began := time.Now()
	var stop atomic.Bool
	var answered atomic.Int64
	var wg sync.WaitGroup
	for _, l := range loads {
		for k := range l.n {
			who := l.people[k%len(l.people)]
			wg.Go(func() {
				for i := 0; !stop.Load(); i++ {
					method, path, body := l.next(k, i)
					sent := time.Now()
					_, status, b, err := call(f.client, method, f.base+path, who.token, body)
					if err == nil && status == 503 && method == "GET" && bytes.Contains(b, []byte("the store ended this read")) {
						f.ended.Add(1)
						continue
					}
					if err != nil || status != l.want {
						err = fmt.Errorf("the load of %s: %s %s after %.0f ms: %d %.300s: %v", who.name, method, path, ms(time.Since(sent)), status, b, err)
					}
					fatal(err)
					answered.Add(1)
				}
			})
		}
	}
	// Until each client has something waiting.
	time.Sleep(time.Second)
	during()
	stop.Store(true)
	wg.Wait()
	return int(answered.Load()), time.Since(began)
}

func apply(body string) (string, string, string) { return "POST", "/v1/apply", body }

func (f *fair) heavy(n int) load {
	return load{f.people["heavy"], n, 200, func(k, i int) (string, string, string) { return apply(notes("heavy", fmt.Sprintf("n%d", k), many, i)) }}
}

func (f *fair) wide(n int) load {
	var turn atomic.Int64
	return load{f.people["wide"], n, 200, func(k, _ int) (string, string, string) {
		i := int(turn.Add(1))
		return apply(notes(fmt.Sprintf("wide/c%d", i%spread), fmt.Sprintf("n%d", k), 100, i))
	}}
}

func (f *fair) lists(n int) load {
	return load{f.people["listed"], n, 200, func(int, int) (string, string, string) { return "GET", "/v1/objects?tenant=root/listed&kind=note", "" }}
}

// questions asks what is wrong with a workload, with all of the tenant's, what became of the
// changeset that made them, and for a page of one.
func (f *fair) questions(n int) load {
	return load{f.people["asker"], n, 200, func(k, i int) (string, string, string) {
		of := fmt.Sprintf("tenant=root/asker&name=w%d", (k*31+i)%many)
		return "GET", []string{"/v1/explain?kind=workload&" + of, "/v1/problems?tenant=root/asker", "/v1/outcomes?changeset=" + f.asked, "/v1/view?" + of}[i%4], ""
	}}
}

func (f *fair) stranger(n int) load {
	return load{f.people["stranger"], n, 403, func(k, i int) (string, string, string) { return apply(notes("quiet", fmt.Sprintf("n%d", k), many, i)) }}
}

func runFair(args []string) {
	fs := flag.NewFlagSet("fair", flag.ExitOnError)
	addr := fs.String("addr", "", "ngd's address, IP:PORT")
	pin := fs.String("pin", "", "the pin of ngd's authority")
	file := fs.String("people", "", "a file of lines NAME TOKEN")
	node := fs.String("node", "", "the built ng-fakenode: it keeps a session beside every load")
	seconds := fs.Int("seconds", 8, "how long each load runs")
	fs.Parse(args)
	if *addr == "" || *pin == "" || *file == "" {
		usage()
	}
	text, err := os.ReadFile(*file)
	fatal(err)
	f := &fair{base: "https://" + *addr, people: map[string][]person{}, seconds: time.Duration(*seconds) * time.Second,
		client: &http.Client{Timeout: 60 * time.Second, Transport: &http.Transport{TLSClientConfig: pinned(*pin), MaxIdleConnsPerHost: 4 * clients,
			IdleConnTimeout: 30 * time.Second}}} // before the server's 75 s, or a write may meet a connection just closed
	words := strings.Fields(string(text))
	for i := 0; i+1 < len(words); i += 2 {
		tenant, _, _ := strings.Cut(words[i], "-")
		f.people[tenant] = append(f.people[tenant], person{words[i], words[i+1]})
	}
	f.setUp()

	fmt.Printf("      | %-34s | %4s | %8s | %8s | %3s |\n", "one object applied, beside", "runs", "median", "longest", "log")
	times, _ := f.small("nothing")
	f.alone = pct(times, 50)
	judged := func(name string, l load) {
		var entries int
		n, took := f.beside([]load{l}, func() { _, entries = f.small(name) })
		f.judge(entries <= most, "%s: %d entries at most from its sending to its own, of %d. The load was answered every %.1f ms; the longest of the last 1,000 write turns took %.1f ms",
			name, entries, most, ms(took)/float64(n), float64(f.figure("write_turn_longest_us"))/1000)
	}
	judged(fmt.Sprintf("%d writers of %d objects", clients, many), f.heavy(clients))
	judged(fmt.Sprintf("a tenant writing from %d below it", spread), f.wide(clients))

	// Readers beside readers: what another tenant's question waits for, and the small apply's time,
	// which is not judged: this program runs on the same processors, which reading takes too.
	readers := func(name string, l load, what, where string) {
		var took []time.Duration
		third := f.people["third"][0]
		n, _ := f.beside([]load{l}, func() {
			done := make(chan struct{})
			go func() {
				times, _ = f.small(name)
				close(done)
			}()
			for {
				select {
				case <-done:
					return
				default:
					_, t := f.ask(third, "GET", where, "")
					took = append(took, t)
				}
			}
		})
		slices.Sort(took)
		f.judge(took[len(took)-1] < 5*time.Second, "beside %d answers to another tenant: %d %s of a third, median %.1f ms, longest %.1f ms, of 5000",
			n, len(took), what, ms(pct(took, 50)), ms(took[len(took)-1]))
		fmt.Printf("      the small apply beside them: median %.1f ms, and alone %.1f, which is %.1f times\n", ms(pct(times, 50)), ms(f.alone), float64(pct(times, 50))/float64(f.alone))
	}
	readers(fmt.Sprintf("%d clients listing %d objects", clients, many), f.lists(clients), fmt.Sprintf("lists of %d objects", many), "/v1/objects?tenant=root/third&kind=note")
	readers(fmt.Sprintf("%d clients asking of %d workloads", clients, many), f.questions(clients), "pages of problems", "/v1/problems?tenant=root/third")

	judged(fmt.Sprintf("%d writers refused in its tenant", clients), f.stranger(clients))
	f.slowBodies()
	if *node == "" {
		fmt.Println("      not run: a node's session beside every load (no ng-fakenode was given)")
	} else {
		f.session(*node)
	}
	fmt.Printf("      write turns %d, refused %d; read turns %d, refused %d\n", f.figure("write_turns"), f.figure("writes_refused"), f.figure("read_turns"), f.figure("reads_refused"))
	if f.failed {
		os.Exit(1)
	}
}

// slowBodies has one actor send bodies that never end: a sixth is refused before its body is
// read, another actor is served, and the first is again once its own have gone.
func (f *fair) slowBodies() {
	slow, other := f.people["heavy"][0], f.people["quiet"][0]
	begin := func() (*io.PipeWriter, chan string) {
		r, w := io.Pipe()
		req, _ := http.NewRequest("POST", f.base+"/v1/apply", r)
		req.Header.Set("Authorization", "Bearer "+slow.token)
		answer := make(chan string, 1)
		go func() {
			rep, err := f.client.Do(req)
			if err != nil {
				answer <- "gone"
				return
			}
			b, _ := io.ReadAll(rep.Body)
			rep.Body.Close()
			answer <- fmt.Sprintf("%d %s", rep.StatusCode, b)
		}()
		w.Write([]byte(`{"tenant":`))
		return w, answer
	}
	var open []*io.PipeWriter
	for range inHand {
		w, _ := begin()
		open = append(open, w)
	}
	time.Sleep(200 * time.Millisecond)
	w, answer := begin()
	said := "nothing within 5 s"
	select {
	case said = <-answer:
	case <-time.After(5 * time.Second):
	}
	w.CloseWithError(io.ErrUnexpectedEOF)
	f.judge(strings.HasPrefix(said, "429 ") && strings.Contains(said, "Q0101") && strings.Contains(said, slow.name), "one actor's sixth request, five bodies unfinished: %.140s", said)
	f.ask(other, "POST", "/v1/apply", notes("quiet", "small", 1, 1))
	for _, w := range open {
		w.CloseWithError(io.ErrUnexpectedEOF)
	}
	time.Sleep(200 * time.Millisecond)
	f.ask(slow, "POST", "/v1/apply", notes("heavy", "n0", 1, 1))
	f.judge(true, "another actor was served meanwhile, and the first once its own had gone")
}

// session has a node with no machine join, keep its session for a minute beside every load at
// once, and be given a workload that the quiet tenant applies halfway.
func (f *fair) session(fakenode string) {
	dir, err := os.MkdirTemp("", "ngfair")
	fatal(err)
	defer os.RemoveAll(dir)
	uuid := func(n int) string { return fmt.Sprintf("00000000-0000-4000-8000-%012d", n) }
	b, _ := f.ask(f.root(), "POST", "/v1/node/add", fmt.Sprintf(`{"name":"fake","request_id":%q}`, uuid(1)))
	var added struct{ Join string }
	fatal(json.Unmarshal(b, &added))
	join := filepath.Join(dir, "join")
	fatal(os.WriteFile(join, []byte(added.Join), 0o600))
	cmd := exec.Command(fakenode, "node", join, filepath.Join(dir, "key"))
	cmd.Stderr = os.Stderr
	in, err := cmd.StdinPipe()
	fatal(err)
	out, err := cmd.StdoutPipe()
	fatal(err)
	fatal(cmd.Start())
	defer func() { cmd.Process.Kill(); cmd.Wait() }()

	var ended atomic.Bool
	placed := make(chan time.Time, 100)
	lines := bufio.NewScanner(out)
	lines.Buffer(nil, 2<<20)
	report := func(session json.RawMessage) {
		fmt.Fprintf(in, `{"Report":{"session":%s,"seq":1,"applied":null,"executions":[],"volumes":[],"gateways":[],"signed_out":[],"facts":null}}`+"\n", session)
	}
	go func() {
		for lines.Scan() {
			var m struct {
				Welcome *struct{ Session json.RawMessage }
				Put     json.RawMessage
			}
			if json.Unmarshal(lines.Bytes(), &m) == nil && m.Welcome != nil {
				report(m.Welcome.Session)
			}
			if bytes.Contains(m.Put, []byte(`"example.test/quiet"`)) {
				placed <- time.Now()
			}
		}
		ended.Store(true)
	}()
	time.Sleep(2 * time.Second)
	sessions := func() string {
		b, _ := f.ask(f.root(), "GET", "/v1/objects?tenant=root&kind=node_session", "")
		var all []struct{ ID, State string }
		fatal(json.Unmarshal(b, &all))
		return fmt.Sprint(all)
	}
	// place applies a new workload of the quiet tenant and waits until its node is told of it.
	place := func(name, when string, most time.Duration) {
		sent := time.Now()
		f.ask(f.people["quiet"][0], "POST", "/v1/apply", fmt.Sprintf(`{"tenant":"root/quiet","changeset":{"changes":[{"op":"put","kind":"workload","name":%q,"fields":{"image":"example.test/quiet:1"}}]}}`, name))
		applied := time.Since(sent)
		select {
		case at := <-placed:
			f.judge(true, "%s, a new workload was applied in %.0f ms and with its node %.0f ms after it was sent", when, ms(applied), ms(at.Sub(sent)))
		case <-time.After(most):
			f.judge(false, "%s, a new workload was not with its node %v after it was sent", when, most)
		}
	}
	first := sessions()
	place("before", "with no load", 20*time.Second)
	// ngd lets one address have 64 connections, and all of these come from one.
	f.beside([]load{f.heavy(16), f.wide(12), f.lists(10), f.questions(10)}, func() {
		start := time.Now()
		f.small("every load at once")
		place("new", "beside every load", 20*time.Second)
		time.Sleep(time.Until(start.Add(time.Minute)))
		f.judge(!ended.Load() && len(first) > 4 && sessions() == first, "beside every load, the node kept its session for a minute: %s", first)
		fmt.Printf("      reads of the load that the store ended to cut its log: %d\n", f.ended.Load())
	})
}
