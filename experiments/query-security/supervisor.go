package main

// Fix round: the supervisor that stands in for the control plane. It admits
// each tenant query through a per-tenant concurrency cap and queue and a
// global cap, runs it in a worker process placed in a cgroup (Linux), and
// kills the worker at its deadline plus a margin. Two worker models:
//   proc: a new process per query (`qs worker --one`)
//   pool: long-lived workers per tenant, one query at a time each,
//         restarted after a kill.

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"sync"
	"time"
)

type supConfig struct {
	perTenant  int           // concurrent queries per tenant
	global     int           // concurrent queries in total
	queueMax   time.Duration // longest wait for admission
	margin     time.Duration // kill at deadline + margin
	cgRoot     string        // "" disables cgroups
	cgMethod   string        // files (CLONE_INTO_CGROUP) or systemd (systemd-run --scope)
	workerMem  int64         // bytes per worker (memory.max), swap 0
	tenantCPU  int           // CPUs per tenant (cpu.max)
	workerHeap int64         // SQLite heap limit inside each worker, MB
}

func supervisorConfigFromEnv() supConfig {
	c := supConfig{perTenant: 4, global: 16, queueMax: 2 * time.Second, margin: 30 * time.Millisecond,
		cgRoot: "/sys/fs/cgroup/qs", cgMethod: "files", workerMem: 128 << 20, tenantCPU: 2, workerHeap: 48}
	fmt.Sscan(envOr("QS_PER_TENANT", "4"), &c.perTenant)
	fmt.Sscan(envOr("QS_GLOBAL", "16"), &c.global)
	if m := os.Getenv("QS_MARGIN_MS"); m != "" {
		var n int
		fmt.Sscan(m, &n)
		c.margin = time.Duration(n) * time.Millisecond
	}
	if v, ok := os.LookupEnv("QS_CGROUP"); ok {
		c.cgRoot = v
	}
	c.cgMethod = envOr("QS_CG_METHOD", c.cgMethod)
	if m := os.Getenv("QS_WORKER_MEM_MB"); m != "" {
		fmt.Sscan(m, &c.workerMem)
		c.workerMem <<= 20
	}
	if h := os.Getenv("QS_WORKER_HEAP_MB"); h != "" {
		fmt.Sscan(h, &c.workerHeap)
	}
	if !cgroupsSupported() {
		c.cgRoot = ""
	}
	return c
}

type slot struct {
	tenant string
	i      int
	cg     *cgroup // nil without cgroups
	// pool mode
	cmd *exec.Cmd
	in  io.WriteCloser
	out *bufio.Reader
}

type supervisor struct {
	model  string
	cfg    supConfig
	self   string
	mu     sync.Mutex
	slots  map[string]chan *slot
	global chan struct{}
}

func newSupervisor(model string, cfg supConfig) *supervisor {
	self, _ := os.Executable()
	return &supervisor{model: model, cfg: cfg, self: self, slots: map[string]chan *slot{}, global: make(chan struct{}, cfg.global)}
}

func (s *supervisor) tenantSlots(tenant string) chan *slot {
	s.mu.Lock()
	defer s.mu.Unlock()
	ch, ok := s.slots[tenant]
	if !ok {
		ch = make(chan *slot, s.cfg.perTenant)
		for i := 0; i < s.cfg.perTenant; i++ {
			sl := &slot{tenant: tenant, i: i}
			if s.cfg.cgRoot != "" {
				cg, err := setupCgroup(s.cfg, tenant, i)
				if err != nil {
					fmt.Fprintln(os.Stderr, "cgroup:", err)
				} else {
					sl.cg = cg
				}
			}
			ch <- sl
		}
		s.slots[tenant] = ch
	}
	return ch
}

func (s *supervisor) close() {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, ch := range s.slots {
		for len(ch) > 0 {
			sl := <-ch
			s.stop(sl)
		}
	}
}

func (s *supervisor) stop(sl *slot) {
	if sl.cmd != nil {
		sl.cmd.Process.Kill()
		sl.cmd.Wait()
		sl.cmd = nil
	}
}

func (s *supervisor) deadline(rq wreq) time.Duration {
	if rq.DeadlineMS > 0 {
		return time.Duration(rq.DeadlineMS) * time.Millisecond
	}
	if d, ok := actorDeadline[rq.Actor]; ok {
		return d
	}
	return defaultBudget.deadline
}

func (s *supervisor) spawn(sl *slot, args ...string) (*exec.Cmd, io.WriteCloser, *bufio.Reader, error) {
	var cmd *exec.Cmd
	if sl.cg != nil && s.cfg.cgMethod == "systemd" {
		a := []string{"--scope", "--quiet", "--collect",
			fmt.Sprintf("-pMemoryMax=%d", s.cfg.workerMem), "-pMemorySwapMax=0",
			fmt.Sprintf("-pCPUQuota=%d%%", 100*s.cfg.tenantCPU), s.self}
		cmd = exec.Command("systemd-run", append(a, args...)...)
	} else {
		cmd = exec.Command(s.self, args...)
		if sl.cg != nil {
			cmd.SysProcAttr = sl.cg.attr()
		}
	}
	cmd.Env = append(os.Environ(), fmt.Sprintf("QS_HEAP_MB=%d", s.cfg.workerHeap))
	cmd.Stderr = os.Stderr
	in, err := cmd.StdinPipe()
	if err != nil {
		return nil, nil, nil, err
	}
	outp, err := cmd.StdoutPipe()
	if err != nil {
		return nil, nil, nil, err
	}
	if err := cmd.Start(); err != nil {
		return nil, nil, nil, err
	}
	return cmd, in, bufio.NewReaderSize(outp, 1<<20), nil
}

// run admits, executes and, if needed, kills. Always returns a result.
func (s *supervisor) run(rq wreq) *wres {
	t0 := time.Now()
	res := func(r *wres) *wres {
		r.TotalUS = time.Since(t0).Microseconds()
		return r
	}
	ch := s.tenantSlots(rq.Actor)
	var sl *slot
	select {
	case sl = <-ch:
	case <-time.After(s.cfg.queueMax):
		return res(&wres{ID: rq.ID, Over: "queue", QueueUS: time.Since(t0).Microseconds()})
	}
	defer func() { ch <- sl }()
	select {
	case s.global <- struct{}{}:
	case <-time.After(s.cfg.queueMax - time.Since(t0)):
		return res(&wres{ID: rq.ID, Over: "queue", QueueUS: time.Since(t0).Microseconds()})
	}
	defer func() { <-s.global }()
	queued := time.Since(t0)

	tSpawn := time.Now()
	var oomBefore int64
	if sl.cg != nil {
		oomBefore = sl.cg.oomKills()
	}
	if s.model == "proc" || sl.cmd == nil {
		args := []string{"worker"}
		if s.model == "proc" {
			args = append(args, "--one")
		}
		cmd, in, out, err := s.spawn(sl, args...)
		if err != nil {
			return res(&wres{ID: rq.ID, Err: rejected(rq.ID), Detail: "spawn: " + err.Error()})
		}
		sl.cmd, sl.in, sl.out = cmd, in, out
	}
	b, _ := json.Marshal(rq)
	sl.in.Write(append(b, '\n'))
	if s.model == "proc" {
		sl.in.Close()
	}
	lines := make(chan *wres, 2)
	go func(out *bufio.Reader) {
		for i := 0; i < 2; i++ {
			line, err := out.ReadBytes('\n')
			if err != nil {
				close(lines)
				return
			}
			var r wres
			json.Unmarshal(line, &r)
			lines <- &r
		}
	}(sl.out)
	var started time.Time
	var spawnUS int64
	killAt := time.NewTimer(2 * time.Second) // start-up allowance
	defer killAt.Stop()
	kill := func(reason string) *wres {
		s.stop(sl)
		r := &wres{ID: rq.ID, Over: reason, Killed: true, QueueUS: queued.Microseconds(), SpawnUS: spawnUS}
		if !started.IsZero() {
			r.ElapsedUS = time.Since(started).Microseconds()
		}
		if sl.cg != nil && sl.cg.oomKills() > oomBefore {
			r.Over = "memory"
		}
		return res(r)
	}
	for {
		select {
		case r, ok := <-lines:
			if !ok {
				// The worker died without answering: the kernel's OOM killer
				// (memory.max) or a crash.
				return kill("worker died")
			}
			if r.Started {
				started = time.Now()
				spawnUS = started.Sub(tSpawn).Microseconds()
				killAt.Reset(s.deadline(rq) + s.cfg.margin)
				continue
			}
			if s.model == "proc" {
				sl.cmd.Wait()
				sl.cmd = nil
			}
			r.QueueUS, r.SpawnUS = queued.Microseconds(), spawnUS
			return res(r)
		case <-killAt.C:
			return kill("time")
		}
	}
}
