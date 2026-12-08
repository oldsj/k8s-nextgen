package main

// readflood: what a flood of reads does to sessions and controllers (REPORT-stage2.md,
// "Controllers and admission"). The store has 4 read connections and a 2 s read budget. The fair
// queue bounds writes; reads have no queue. Every report a node sends, every assignment set,
// every controller's work and admission's tenant ancestry each need a read.
//
// A fake node holds three healthy workloads and a crash loop. For N = 0, 8 and 32 readers that
// loop on GET /v1/decisions (all decisions, up to the page limit) for 20 s, it applies one new
// workload and measures how long it takes to converge, and counts the fake node's refusals and
// reconnects and the server's closed connections.

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

func init() { stage2Attacks["readflood"] = attackReadFlood }

func attackReadFlood() bool {
	ok := true
	tf, toks := makeTokens("readflood", "owner")
	own := toks["owner"]
	b, err := exec.Command(*bin, "token", "add", "--file", tf, "--node", "fake-a").Output()
	if err != nil {
		panic(err)
	}
	l := strings.Split(strings.TrimSpace(string(b)), "\n")
	ntok := l[len(l)-1]
	s := newServer("readflood", tf, []string{"NEXTGEN_TEST_HOOKS=1"}, "--time-scale", "10", "--progress-deadline", "8s")
	s.start()
	defer s.stop()
	c := s.as(own)
	c.must("root", put("tenant", "rf", map[string]any{}))
	fdir := filepath.Join(*work, "readflood", "fake")
	os.MkdirAll(fdir, 0o755)
	flog := filepath.Join(fdir, "log")
	lf, _ := os.Create(flog)
	script := "h1=ok,h2=ok,h3=ok,cb=crashready:400ms"
	for i := 0; i < 3; i++ {
		script += fmt.Sprintf(",n%d=ok", i)
	}
	fk := exec.Command(*bin, "fake", "run", "--server", s.base, "--node", "fake-a", "--token", ntok, "--dir", fdir, "--script", script, "--time-scale", "10")
	fk.Stdout, fk.Stderr = lf, lf
	fk.Start()
	defer fk.Process.Kill()
	wf := func(name string) chg {
		return put("workload", name, map[string]any{"image": "docker.io/library/busybox:1.37", "command": []string{"sleep", "3600"}, "ready_within": "1s", "port": 8080})
	}
	c.must("rf", wf("h1"), wf("h2"), wf("h3"), wf("cb"))
	for _, h := range []string{"h1", "h2", "h3"} {
		if o, conv := waitCLI(s, own, "converged", 20*time.Second, "view", "workload", h, "--tenant", "rf", "--field", "outcome.state"); !conv {
			panic(h + " did not converge: " + o)
		}
	}
	countLog := func(pat string) int {
		b, _ := os.ReadFile(flog)
		return strings.Count(string(b), pat)
	}
	countErr := func(pat string) int {
		b, _ := os.ReadFile(s.errLog)
		return strings.Count(string(b), pat)
	}
	for i, n := range []int{0, 8, 32} {
		var stop atomic.Bool
		var reqs, errs, budget atomic.Int64
		var wg sync.WaitGroup
		for g := 0; g < n; g++ {
			wg.Add(1)
			go func() {
				defer wg.Done()
				for !stop.Load() {
					code, _, err := c.call("GET", "/v1/decisions?after=0&limit=100000", nil)
					reqs.Add(1)
					if err != nil || code/100 != 2 {
						errs.Add(1)
						if code == 429 || code == 422 {
							budget.Add(1)
						}
					}
				}
			}()
		}
		r0, w0, s0 := countLog("refused"), countLog("welcomed"), countErr("connection silent")
		time.Sleep(2 * time.Second)
		name := fmt.Sprintf("n%d", i)
		t0 := time.Now()
		code, res, err := c.apply("rf", "", wf(name))
		applyMs := time.Since(t0).Milliseconds()
		var conv bool
		var took time.Duration
		if err == nil && code/100 == 2 {
			for end := time.Now().Add(18 * time.Second); time.Now().Before(end); time.Sleep(200 * time.Millisecond) {
				if cli(s, own, "view", "workload", name, "--tenant", "rf", "--field", "outcome.state") == "converged" {
					conv, took = true, time.Since(t0)
					break
				}
			}
		}
		rest := 20*time.Second - time.Since(t0) - 2*time.Second
		if rest > 0 {
			time.Sleep(rest)
		}
		stop.Store(true)
		wg.Wait()
		time.Sleep(time.Second)
		ostate := cli(s, own, "view", "workload", name, "--tenant", "rf", "--field", "outcome.state")
		say("N=%d readers for 20 s: %d reads (%d failed, %d over the read budget); the new workload's apply %d ms (HTTP %d %s); converged %v after %.1f s; now %s; fake-a refused %d times and was welcomed %d times; the server closed %d silent connections; h1 %s",
			n, reqs.Load(), errs.Load(), budget.Load(), applyMs, code, res.short(), conv, took.Seconds(), ostate,
			countLog("refused")-r0, countLog("welcomed")-w0, countErr("connection silent")-s0,
			cli(s, own, "view", "workload", "h1", "--tenant", "rf", "--field", "outcome.state"))
		if n > 0 && !conv {
			broke(&ok, "N=%d readers: a new workload did not converge within 18 s (progress deadline 8 s): %s", n, ostate)
		}
		if ostate == "failed" {
			broke(&ok, "N=%d readers: the new workload's outcome failed while the node was healthy", n)
		}
	}
	say("status: decision_refusals %v, decision_resends %v, decision_longest_wait_ms %v, failed_entries %v",
		c.status()["decision_refusals"], c.status()["decision_resends"], c.status()["decision_longest_wait_ms"], c.status()["failed_entries"])
	b, _ = os.ReadFile(flog)
	lines := strings.Split(strings.TrimSpace(string(b)), "\n")
	say("fake-a's last log lines:\n%s", indent(strings.Join(lines[max(0, len(lines)-8):], "\n")))
	return ok
}
