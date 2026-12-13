// Command loadgen is the load client of PLAN.md's slices S1 and S2: clients that commit through
// ngstore's POST /commit and retry under request IDs until each write has a definite answer.
//
// Each logical write has a request ID and a content hash that stay the same across its retries.
// Each attempt makes a fresh object (identity and name), so the state shows which attempt, if
// any, landed. Every write ends as one line in the acknowledgement file:
//
//	A <request> <verdict> <index> <object that landed> <attempts>   an answer Applied or Replayed
//	F <request> <verdict> <index> - <attempts>                      an answer that failed
//	U <request> - 0 - <attempts>                                     no definite answer in time
//
// where <attempts> is every attempt's object identity, comma-separated, all in hex. ngstore
// check reads the file against a state database.
//
// Usage:
//
//	loadgen run --url URL --clients N --duration D --grace D --out FILE --actor HEX --tenant HEX --kind HEX
//	loadgen wait-ready --url URL --timeout D
//	loadgen digest --url URL
//	loadgen stop --url URL
//
// stop asks the member for a clean stop and waits for its answer.
//
// run's --url may name several members, comma-separated (PLAN.md, slice S4): each client sends
// to one, and after an answer that is not definite (421 from a member that does not lead, 503,
// 504, 425, or no answer) it sends the same write's next attempt to the next member.
//
// Standard library only.
package main

import (
	"bufio"
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

func main() {
	if len(os.Args) < 2 {
		usage()
	}
	var err error
	switch os.Args[1] {
	case "run":
		err = run(os.Args[2:])
	case "wait-ready":
		err = waitReady(os.Args[2:])
	case "digest":
		err = digest(os.Args[2:])
	case "stop":
		err = stop(os.Args[2:])
	default:
		usage()
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "loadgen: %v\n", err)
		os.Exit(1)
	}
}

func usage() {
	fmt.Fprintln(os.Stderr, `usage:
  loadgen run --url URL --clients N --duration D --grace D --out FILE --actor HEX --tenant HEX --kind HEX
  loadgen wait-ready --url URL --timeout D
  loadgen digest --url URL
  loadgen stop --url URL`)
	os.Exit(2)
}

func random16() []byte {
	b := make([]byte, 16)
	if _, err := rand.Read(b); err != nil {
		panic(err)
	}
	return b
}

func id16(s string) ([]byte, error) {
	b, err := hex.DecodeString(s)
	if err != nil || len(b) != 16 {
		return nil, fmt.Errorf("%q is not 16 bytes of hex", s)
	}
	return b, nil
}

// Every byte string is a lowercase hex string: identities, hashes and field values (ng-model's
// Id, Hash and Raw), a request's reply, and a commit's reply.
type request struct {
	Actor   string `json:"actor"`
	ID      string `json:"id"`
	Content string `json:"content"`
	Reply   string `json:"reply"`
}

type rowOp struct {
	Op      string            `json:"op"`
	ID      string            `json:"id"`
	Tenant  string            `json:"tenant"`
	Kind    string            `json:"kind"`
	KindRev uint64            `json:"kind_rev"`
	Class   string            `json:"class"`
	Name    string            `json:"name"`
	Rev     uint64            `json:"rev"`
	Prev    uint64            `json:"prev"`
	Writer  string            `json:"writer"`
	Target  *string           `json:"target"`
	Set     map[string]string `json:"set"`
	Old     map[string]string `json:"old"`
}

type changeset struct {
	ID      string  `json:"id"`
	Agent   *string `json:"agent"`
	Diff    string  `json:"diff"`
	Changes uint32  `json:"changes"`
}

type proposal struct {
	Base       *uint64              `json:"base"`
	Generation uint32               `json:"generation"`
	Tenant     string               `json:"tenant"`
	Actor      string               `json:"actor"`
	Body       map[string]changeset `json:"body"`
	Request    *request             `json:"request"`
	Rows       []rowOp              `json:"rows"`
	Refs       []struct{}           `json:"refs"`
	Resolves   []struct{}           `json:"resolves"`
}

type committed struct {
	Index   uint64  `json:"index"`
	Time    int64   `json:"time"`
	Running int64   `json:"running"`
	Verdict string  `json:"verdict"`
	Reply   *string `json:"reply"`
}

type load struct {
	urls                []string
	actor, tenant, kind []byte
	client              *http.Client
	deadline, giveUp    time.Time

	mu  sync.Mutex
	out *bufio.Writer

	acked, ackedInTime, unknown, failed, attempts atomic.Int64
}

func (l *load) line(s string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.out.WriteString(s)
	l.out.WriteByte('\n')
}

// attempt sends one attempt. ok is false when there was no definite answer.
func (l *load) attempt(url string, reqID, content, obj []byte) (c committed, ok bool, err error) {
	diff := sha256.Sum256(obj)
	value := make([]byte, 64)
	copy(value, obj)
	h := hex.EncodeToString
	p := proposal{
		Generation: 1,
		Tenant:     h(l.tenant),
		Actor:      h(l.actor),
		Body:       map[string]changeset{"Changeset": {ID: h(obj), Diff: h(diff[:]), Changes: 1}},
		Request:    &request{Actor: h(l.actor), ID: h(reqID), Content: h(content), Reply: h(obj)},
		Rows: []rowOp{{
			Op: "Insert", ID: h(obj), Tenant: h(l.tenant), Kind: h(l.kind), KindRev: 1,
			Class: "Declared", Name: "o-" + h(obj), Rev: 1, Prev: 0,
			Writer: h(l.actor), Set: map[string]string{"1": h(value)}, Old: map[string]string{},
		}},
		Refs:     []struct{}{},
		Resolves: []struct{}{},
	}
	body, err := json.Marshal(p)
	if err != nil {
		return c, false, err
	}
	resp, err := l.client.Post(url+"/commit", "application/json", bytes.NewReader(body))
	if err != nil {
		return c, false, nil
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(resp.Body)
	if err != nil {
		return c, false, nil
	}
	switch resp.StatusCode {
	case http.StatusOK:
		if err := json.Unmarshal(b, &c); err != nil {
			return c, false, fmt.Errorf("an answer that does not decode: %v: %s", err, b)
		}
		return c, true, nil
	case http.StatusMisdirectedRequest, http.StatusGatewayTimeout, http.StatusServiceUnavailable, http.StatusTooEarly:
		return c, false, nil
	default:
		return c, false, fmt.Errorf("HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(b)))
	}
}

func (l *load) client1(n int, wg *sync.WaitGroup, errs chan<- error) {
	defer wg.Done()
	cur := n % len(l.urls)
	for time.Now().Before(l.deadline) {
		reqID := random16()
		sum := sha256.Sum256(reqID)
		var tried []string
		backoff := 20 * time.Millisecond
		for {
			obj := random16()
			tried = append(tried, hex.EncodeToString(obj))
			l.attempts.Add(1)
			c, ok, err := l.attempt(l.urls[cur], reqID, sum[:], obj)
			if err != nil {
				errs <- err
				l.line(fmt.Sprintf("U %x - 0 - %s", reqID, strings.Join(tried, ",")))
				return
			}
			if ok {
				switch c.Verdict {
				case "Applied", "Replayed":
					landed := obj
					var reply []byte
					if c.Reply != nil {
						if reply, err = hex.DecodeString(*c.Reply); err != nil {
							errs <- fmt.Errorf("a %s answer with a reply that is not hex: %q", c.Verdict, *c.Reply)
							return
						}
					}
					if c.Verdict == "Replayed" || len(reply) == 16 {
						landed = reply
					}
					if len(landed) != 16 {
						errs <- fmt.Errorf("a %s answer with a reply of %d bytes", c.Verdict, len(landed))
						return
					}
					l.acked.Add(1)
					if time.Now().Before(l.deadline) {
						l.ackedInTime.Add(1)
					}
					l.line(fmt.Sprintf("A %x %s %d %x %s", reqID, c.Verdict, c.Index, landed, strings.Join(tried, ",")))
				default:
					l.failed.Add(1)
					l.line(fmt.Sprintf("F %x %s %d - %s", reqID, c.Verdict, c.Index, strings.Join(tried, ",")))
				}
				break
			}
			cur = (cur + 1) % len(l.urls)
			if time.Now().After(l.giveUp) {
				l.unknown.Add(1)
				l.line(fmt.Sprintf("U %x - 0 - %s", reqID, strings.Join(tried, ",")))
				break
			}
			time.Sleep(backoff)
			if backoff < 200*time.Millisecond {
				backoff *= 2
			}
		}
	}
}

func run(args []string) error {
	fs := flag.NewFlagSet("run", flag.ContinueOnError)
	url := fs.String("url", "", "the member's URL")
	clients := fs.Int("clients", 32, "clients at once")
	duration := fs.Duration("duration", 3*time.Second, "how long new writes start")
	grace := fs.Duration("grace", 30*time.Second, "how long past the duration a write is retried")
	out := fs.String("out", "", "the acknowledgement file to write")
	actor := fs.String("actor", "", "the actor, 16 bytes of hex")
	tenant := fs.String("tenant", "", "the tenant, 16 bytes of hex")
	kind := fs.String("kind", "", "the kind, 16 bytes of hex")
	syncEvery := fs.Duration("sync-every", 0, "flush and sync the acknowledgement file this often, so that a power cut leaves what was synced (0: only at the end)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() > 0 || *url == "" || *out == "" || *clients < 1 {
		return errors.New("run needs --url and --out, at least one client, and no other words")
	}
	l := &load{}
	for _, u := range strings.Split(*url, ",") {
		if u = strings.TrimRight(strings.TrimSpace(u), "/"); u != "" {
			l.urls = append(l.urls, u)
		}
	}
	if len(l.urls) == 0 {
		return errors.New("run needs --url")
	}
	var err error
	if l.actor, err = id16(*actor); err != nil {
		return err
	}
	if l.tenant, err = id16(*tenant); err != nil {
		return err
	}
	if l.kind, err = id16(*kind); err != nil {
		return err
	}
	f, err := os.Create(*out)
	if err != nil {
		return err
	}
	defer f.Close()
	l.out = bufio.NewWriter(f)
	l.client = &http.Client{
		Timeout:   15 * time.Second,
		Transport: &http.Transport{MaxIdleConnsPerHost: *clients, MaxConnsPerHost: *clients, DisableCompression: true},
	}
	start := time.Now()
	l.deadline = start.Add(*duration)
	l.giveUp = l.deadline.Add(*grace)
	var wg sync.WaitGroup
	errs := make(chan error, *clients)
	for n := range *clients {
		wg.Add(1)
		go l.client1(n, &wg, errs)
	}
	stopSync := make(chan struct{})
	synced := make(chan error, 1)
	if *syncEvery > 0 {
		go func() {
			t := time.NewTicker(*syncEvery)
			defer t.Stop()
			for {
				select {
				case <-stopSync:
					synced <- nil
					return
				case <-t.C:
					l.mu.Lock()
					err := l.out.Flush()
					if err == nil {
						err = f.Sync()
					}
					l.mu.Unlock()
					if err != nil {
						synced <- err
						return
					}
				}
			}
		}()
	}
	wg.Wait()
	close(errs)
	if *syncEvery > 0 {
		close(stopSync)
		if err := <-synced; err != nil {
			return err
		}
	}
	if err := l.out.Flush(); err != nil {
		return err
	}
	if err := f.Sync(); err != nil {
		return err
	}
	fmt.Printf("loadgen: clients=%d seconds=%.1f acknowledged=%d unknown=%d failed=%d attempts=%d commits_per_sec=%.0f\n",
		*clients, duration.Seconds(), l.acked.Load(), l.unknown.Load(), l.failed.Load(), l.attempts.Load(),
		float64(l.ackedInTime.Load())/duration.Seconds())
	var first error
	for e := range errs {
		if first == nil {
			first = e
		}
	}
	return first
}

func get(url string) ([]byte, int, error) {
	c := &http.Client{Timeout: 5 * time.Second}
	resp, err := c.Get(url)
	if err != nil {
		return nil, 0, err
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(resp.Body)
	return b, resp.StatusCode, err
}

func waitReady(args []string) error {
	fs := flag.NewFlagSet("wait-ready", flag.ContinueOnError)
	url := fs.String("url", "", "the member's URL")
	timeout := fs.Duration("timeout", 30*time.Second, "how long to wait")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() > 0 || *url == "" {
		return errors.New("wait-ready needs --url and no other words")
	}
	end := time.Now().Add(*timeout)
	last := "no answer"
	for time.Now().Before(end) {
		b, code, err := get(strings.TrimRight(*url, "/") + "/status")
		if err == nil && code == http.StatusOK {
			var s struct {
				Ready   bool    `json:"ready"`
				Halted  *string `json:"halted"`
				Applied *uint64 `json:"applied"`
				Term    uint64  `json:"term"`
			}
			if json.Unmarshal(b, &s) == nil {
				if s.Halted != nil {
					return fmt.Errorf("the member halted: %s", *s.Halted)
				}
				if s.Ready {
					fmt.Printf("ready: %s\n", strings.TrimSpace(string(b)))
					return nil
				}
			}
			last = strings.TrimSpace(string(b))
		} else if err != nil {
			last = err.Error()
		}
		time.Sleep(100 * time.Millisecond)
	}
	return fmt.Errorf("not ready after %v: %s", *timeout, last)
}

func digest(args []string) error {
	fs := flag.NewFlagSet("digest", flag.ContinueOnError)
	url := fs.String("url", "", "the member's URL")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() > 0 || *url == "" {
		return errors.New("digest needs --url and no other words")
	}
	b, code, err := get(strings.TrimRight(*url, "/") + "/digest")
	if err != nil {
		return err
	}
	if code != http.StatusOK {
		return fmt.Errorf("HTTP %d: %s", code, b)
	}
	var d struct {
		Index  uint64 `json:"index"`
		Digest string `json:"digest"`
	}
	if err := json.Unmarshal(b, &d); err != nil {
		return err
	}
	fmt.Printf("index=%d digest=%s\n", d.Index, d.Digest)
	return nil
}

func stop(args []string) error {
	fs := flag.NewFlagSet("stop", flag.ContinueOnError)
	url := fs.String("url", "", "the member's URL")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() > 0 || *url == "" {
		return errors.New("stop needs --url and no other words")
	}
	c := &http.Client{Timeout: 120 * time.Second}
	resp, err := c.Post(strings.TrimRight(*url, "/")+"/stop", "application/json", nil)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(resp.Body)
	if err != nil {
		return err
	}
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("HTTP %d: %s", resp.StatusCode, b)
	}
	fmt.Printf("%s\n", strings.TrimSpace(string(b)))
	return nil
}
