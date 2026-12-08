package main

import (
	"encoding/json"
	"fmt"
	"net"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// rawApply sends an apply on its own connection, waits up to after for a reply, and closes
// the connection. It reports whether a reply came first.
func rawApply(s *server, tok string, body any, after time.Duration) (replied bool, err error) {
	b, _ := json.Marshal(body)
	conn, err := net.Dial("tcp", strings.TrimPrefix(s.base, "http://"))
	if err != nil {
		return false, err
	}
	defer conn.Close()
	fmt.Fprintf(conn, "POST /v1/apply HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n", tok, len(b))
	if _, err := conn.Write(b); err != nil {
		return false, err
	}
	conn.SetReadDeadline(time.Now().Add(after))
	buf := make([]byte, 1)
	n, _ := conn.Read(buf)
	return n > 0, nil
}

func bigChangeset(prefix string, n int) []chg {
	long := strings.Repeat("x", 400)
	var out []chg
	for i := 0; i < n; i++ {
		out = append(out, put("workload", fmt.Sprintf("%s-%d", prefix, i), map[string]any{
			"image": "docker.io/library/busybox:1.37", "command": []string{long, long, long, long, long}}))
	}
	return out
}

// attackAbandon: a client that leaves while waiting for its turn is never proposed; one that
// leaves during its turn still commits, with its outcome.
func attackAbandon() bool {
	ok := true
	tf, tok := makeTokens("abandon", "owner", "loop")
	s := newServer("abandon", tf, nil)
	s.start()
	defer s.stop()
	o := s.as(tok["owner"])
	o.tenant("ab", "root")
	o.tenant("big", "root")

	// How long is one big turn, alone?
	lp := s.as(tok["loop"])
	t0 := time.Now()
	lp.must("big", bigChangeset("probe", 1000)...)
	turn := time.Since(t0)
	st := o.status()
	say("one changeset of 1,000 workloads (about 2 KB each): %v end to end; admit_recent_max_ms %v", turn.Round(time.Millisecond), st["admit_recent_max_ms"])

	// (a) Two big writers as actor loop in tenant ab keep one turn out and one waiting. The
	// abandoning client is the same actor in the same tenant, so it waits behind at least one
	// whole big turn (actors are first in, first out within themselves).
	var stopBig atomic.Bool
	var wg sync.WaitGroup
	var bigN atomic.Int64
	for w := 0; w < 2; w++ {
		wg.Add(1)
		go func(w int) {
			defer wg.Done()
			for i := 0; !stopBig.Load(); i++ {
				code, r, err := lp.apply("ab", "", bigChangeset(fmt.Sprintf("big%d-%d", w, i), 1000)...)
				if err != nil || code != 200 {
					say("big writer: %d %v %s", code, err, r.short())
					time.Sleep(50 * time.Millisecond)
					continue
				}
				bigN.Add(1)
			}
		}(w)
	}
	time.Sleep(2 * turn)
	type trial struct {
		id, name string
		replied  bool
	}
	var trials []trial
	for i := 0; i < 40; i++ {
		tr := trial{id: newID(), name: fmt.Sprintf("gone-%d", i)}
		body := map[string]any{"tenant": "root/ab", "request_id": tr.id, "changeset": map[string]any{"changes": []chg{wl(tr.name)}}}
		var err error
		tr.replied, err = rawApply(s, tok["loop"], body, 15*time.Millisecond)
		if err != nil {
			say("trial %d: %v", i, err)
		}
		trials = append(trials, tr)
		time.Sleep(time.Duration(50+i*7%60) * time.Millisecond)
	}
	stopBig.Store(true)
	wg.Wait()
	say("big changesets committed meanwhile: %d", bigN.Load())
	proposed, repliedFirst := 0, 0
	for _, tr := range trials {
		if tr.replied {
			repliedFirst++
			continue
		}
		_, code := o.get("ab", "workload", tr.name)
		code2, r, _ := lp.apply("ab", tr.id, wl(tr.name))
		if code == 200 || r.Replayed {
			proposed++
			say("abandoned %s: the object exists (GET %d), the retry says %s", tr.name, code, r.short())
		} else if code2 != 200 {
			broke(&ok, "the retry of %s: %d %s", tr.name, code2, r.short())
		}
	}
	say("(a) 40 clients left after 15 ms while a 1,000-object turn was out and another waited ahead of them:")
	say("    %d got a reply before leaving; %d of the rest were proposed; their retries committed", repliedFirst, proposed)
	if proposed > 0 {
		broke(&ok, "%d clients that left while waiting were proposed", proposed)
	}

	// (b) The client leaves during its own turn: the queue is idle, the body is sent, and the
	// client leaves 40 ms later, inside the big turn.
	committed := 0
	for i := 0; i < 10; i++ {
		id := newID()
		pfx := fmt.Sprintf("in%d", i)
		body := map[string]any{"tenant": "root/ab", "request_id": id, "changeset": map[string]any{"changes": bigChangeset(pfx, 1000)}}
		replied, _ := rawApply(s, tok["owner"], body, 40*time.Millisecond)
		time.Sleep(2 * turn)
		code, r, _ := o.apply("ab", id, bigChangeset(pfx, 1000)...)
		cs := fmt.Sprintf("reply names %d outcomes; changesets without outcomes %d", r.Outcomes, o.withoutOutcomes())
		if r.Replayed && r.Outcomes == 1000 && o.withoutOutcomes() == 0 {
			committed++
		} else {
			say("(b) trial %d: replied before leaving %v; retry %d %s; changeset %q", i, replied, code, r.short(), cs)
		}
	}
	say("(b) 10 clients left 40 ms into their own 1,000-object turn: %d committed with 1000 of 1000 outcomes and the retry replayed", committed)
	if committed != 10 {
		broke(&ok, "only %d of 10 abandoned turns committed with their outcomes", committed)
	}
	code, body, _ := o.call("GET", "/v1/changesets?tenant=root/ab", nil)
	say("GET /v1/changesets for tenant ab (about 25 changesets, 22 of 1,000 objects): HTTP %d %s", code, firstLine(string(body), ""))
	invariants(&ok, o, "after the abandons")
	return ok
}
