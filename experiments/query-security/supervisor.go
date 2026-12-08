package main

// The supervisor that stands in for the control plane. It admits each tenant
// query, runs it in a worker process placed in a cgroup (Linux), and kills
// the worker at its deadline plus a margin. Two worker models:
//   proc: a new process per query (`qs worker --one`)
//   pool: long-lived workers per tenant slot, one query at a time each.
//
// Second fix round:
//   - B8: admission is by tenant (the top-level tenant the actor's home
//     tenant belongs to), not by actor, with a fair queue: a free global slot
//     goes to the next waiting tenant in round-robin order.
//   - B9: a pool worker whose anonymous memory stays high after a query is
//     replaced before the next one, so every query starts from a fresh
//     baseline and ends the way it would in a new process.
//   - B10: the worker streams rows as JSON lines; the byte cap applies to the
//     encoded stream, in the worker and again in the supervisor, which never
//     holds more than the cap per query.
//   - B5: on Linux the supervisor moves itself into <root>/sup with
//     cpu.weight 10000 against <root>/t (all workers) at 100.
//   - B7: optional read copy (QS_READ_COPY=<period>): workers read an
//     immutable copy of the store refreshed every period, never the live
//     file; and Quiesce, a gate that drains running queries so a store can
//     checkpoint (QS_GATE, used by `qs storehold`).

import (
	"bufio"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

type supConfig struct {
	perTenant  int           // concurrent queries per tenant
	global     int           // concurrent queries in total
	queueMax   time.Duration // longest wait for admission
	queueDepth int           // most waiting queries per tenant
	margin     time.Duration // kill at deadline + margin
	cgRoot     string        // "" disables cgroups
	cgMethod   string        // files (CLONE_INTO_CGROUP) or systemd (systemd-run --scope)
	workerMem  int64         // bytes per worker (memory.max), swap 0
	tenantCPU  int           // CPUs per tenant (cpu.max)
	workerHeap int64         // SQLite heap limit inside each worker, MB
	recycleMB  int64         // pool: replace a worker whose anon memory exceeds this after a query
	wireBytes  int           // cap on the encoded result stream
	byActor    bool          // QS_ADMIT=actor: the first fix round's admission (B8 before)
	noRecycle  bool          // QS_RECYCLE=0 (B9 before)
	readCopy   time.Duration // 0: workers read the live store
	supWeight  bool          // QS_SUP_WEIGHT=0 disables the supervisor's CPU reservation
}

func supervisorConfigFromEnv() supConfig {
	c := supConfig{perTenant: 4, global: 16, queueMax: 2 * time.Second, queueDepth: 256, margin: 30 * time.Millisecond,
		cgRoot: "/sys/fs/cgroup/qs", cgMethod: "files", workerMem: 128 << 20, tenantCPU: 2, workerHeap: 48,
		recycleMB: 16, wireBytes: defaultBudget.maxBytes, supWeight: true}
	fmt.Sscan(envOr("QS_PER_TENANT", "4"), &c.perTenant)
	fmt.Sscan(envOr("QS_GLOBAL", "16"), &c.global)
	fmt.Sscan(envOr("QS_QUEUE_DEPTH", "256"), &c.queueDepth)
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
	if h := os.Getenv("QS_RECYCLE_MB"); h != "" {
		fmt.Sscan(h, &c.recycleMB)
	}
	c.byActor = os.Getenv("QS_ADMIT") == "actor"
	c.noRecycle = os.Getenv("QS_RECYCLE") == "0"
	c.supWeight = os.Getenv("QS_SUP_WEIGHT") != "0"
	// B7: by default workers read an immutable copy refreshed every second.
	// `qs query` (one query per process) turns it off; QS_READ_COPY=0 too.
	c.readCopy = time.Second
	if p := os.Getenv("QS_READ_COPY"); p != "" {
		c.readCopy, _ = time.ParseDuration(p)
	}
	if !cgroupsSupported() {
		c.cgRoot = ""
	}
	return c
}

// ---- admission: per-tenant cap, global cap, round-robin across tenants ----

type waiter struct {
	tenant  string
	granted bool
	ch      chan struct{}
}

type sched struct {
	mu      sync.Mutex
	cond    *sync.Cond
	cfg     supConfig
	running int
	perT    map[string]int
	queues  map[string][]*waiter
	ring    []string // tenants in round-robin order
	next    int
	gated   bool
}

func newSched(cfg supConfig) *sched {
	s := &sched{cfg: cfg, perT: map[string]int{}, queues: map[string][]*waiter{}}
	s.cond = sync.NewCond(&s.mu)
	return s
}

// dispatch grants free global slots. Each free slot goes to the waiting
// tenant with the fewest queries running (ties: round-robin order), so a
// tenant arriving with nothing running is served by the next free slot.
func (s *sched) dispatch() {
	for !s.gated && s.running < s.cfg.global && len(s.ring) > 0 {
		best := -1
		for i := 0; i < len(s.ring); i++ {
			j := (s.next + i) % len(s.ring)
			t := s.ring[j]
			if len(s.queues[t]) == 0 || s.perT[t] >= s.cfg.perTenant {
				continue
			}
			if best < 0 || s.perT[t] < s.perT[s.ring[best]] {
				best = j
			}
		}
		if best < 0 {
			return
		}
		t := s.ring[best]
		q := s.queues[t]
		w := q[0]
		s.queues[t] = q[1:]
		w.granted = true
		s.running++
		s.perT[t]++
		close(w.ch)
		s.next = (best + 1) % len(s.ring)
	}
}

func (s *sched) acquire(tenant string, timeout time.Duration) error {
	s.mu.Lock()
	if len(s.queues[tenant]) >= s.cfg.queueDepth {
		s.mu.Unlock()
		return errors.New("queue")
	}
	w := &waiter{tenant: tenant, ch: make(chan struct{})}
	if _, ok := s.queues[tenant]; !ok {
		s.ring = append(s.ring, tenant)
	}
	s.queues[tenant] = append(s.queues[tenant], w)
	s.dispatch()
	s.mu.Unlock()
	select {
	case <-w.ch:
		return nil
	case <-time.After(timeout):
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if w.granted {
		return nil
	}
	q := s.queues[tenant]
	for i, x := range q {
		if x == w {
			s.queues[tenant] = append(q[:i:i], q[i+1:]...)
			break
		}
	}
	return errors.New("queue")
}

func (s *sched) release(tenant string) {
	s.mu.Lock()
	s.running--
	s.perT[tenant]--
	s.dispatch()
	s.cond.Broadcast()
	s.mu.Unlock()
}

// Quiesce stops admitting queries, waits until none is running (each ends
// by its deadline plus the kill margin), runs fn, and reopens admission.
func (s *sched) Quiesce(fn func()) time.Duration {
	t0 := time.Now()
	s.mu.Lock()
	s.gated = true
	for s.running > 0 {
		s.cond.Wait()
	}
	s.mu.Unlock()
	fn()
	s.mu.Lock()
	s.gated = false
	s.dispatch()
	s.mu.Unlock()
	return time.Since(t0)
}

// ---- workers ----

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
	model string
	cfg   supConfig
	self  string
	mu    sync.Mutex
	slots map[string]chan *slot
	sch   *sched
	meta  *sql.DB
	home  map[string]string
	copy  *readCopy
}

func newSupervisor(model string, cfg supConfig) *supervisor {
	self, _ := os.Executable()
	s := &supervisor{model: model, cfg: cfg, self: self, slots: map[string]chan *slot{}, sch: newSched(cfg), home: map[string]string{}}
	if cfg.cgRoot != "" && cfg.supWeight {
		if err := reserveSupervisorCPU(cfg); err != nil {
			fmt.Fprintln(os.Stderr, "supervisor cgroup:", err)
		}
	}
	if cfg.readCopy > 0 {
		rc, err := startReadCopy(dbPath, cfg.readCopy)
		if err != nil {
			fmt.Fprintln(os.Stderr, "read copy:", err)
		} else {
			s.copy = rc
		}
	}
	return s
}

// admissionKey: the tenant an actor acts for. The actor's home tenant (its
// shortest grant, as in resolve) charged to its top-level tenant, so a
// tenant's sub-tenants and service accounts share one budget.
func (s *supervisor) admissionKey(actor string) string {
	if s.cfg.byActor {
		return "actor:" + actor
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if h, ok := s.home[actor]; ok {
		return h
	}
	if s.meta == nil {
		s.meta = openMeta()
	}
	now := time.Now().UTC().Format(time.RFC3339)
	var home sql.NullString
	s.meta.QueryRow(`SELECT tenant FROM grants WHERE actor = ? AND valid_from <= ? AND valid_to > ? ORDER BY length(tenant), tenant LIMIT 1`, actor, now, now).Scan(&home)
	key := "actor:" + actor // no grant: the worker will refuse it; keep it apart
	if home.Valid {
		parts := strings.Split(home.String, "/")
		if len(parts) > 2 {
			parts = parts[:2]
		}
		key = strings.Join(parts, "/")
	}
	s.home[actor] = key
	return key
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
	if s.copy != nil {
		s.copy.stop()
	}
	if s.meta != nil {
		s.meta.Close()
	}
}

// stop kills the slot's worker. The answer does not wait for the process
// to be reaped: a worker in a CPU-throttled tenant can take tens of ms to
// exit (B5: up to 58 ms measured); its lock or snapshot goes when it exits.
func (s *supervisor) stop(sl *slot) {
	if sl.cmd != nil {
		sl.cmd.Process.Kill()
		go sl.cmd.Wait()
		sl.cmd = nil
	}
}

// Quiesce: see sched.Quiesce.
func (s *supervisor) Quiesce(fn func()) time.Duration { return s.sch.Quiesce(fn) }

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
	cmd.Env = append(os.Environ(), fmt.Sprintf("QS_HEAP_MB=%d", s.cfg.workerHeap), fmt.Sprintf("QS_WIRE_BYTES=%d", s.cfg.wireBytes))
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
	// The reader's buffer bounds one line; a longer line is over budget.
	return cmd, in, bufio.NewReaderSize(outp, s.cfg.wireBytes+4096), nil
}

// wire is one line from a worker.
type wire struct {
	msg   *wres
	bytes bool // the stream went over the cap
	err   error
}

// run admits, executes and, if needed, kills. Always returns a result.
func (s *supervisor) run(rq wreq) *wres {
	t0 := time.Now()
	res := func(r *wres) *wres {
		r.TotalUS = time.Since(t0).Microseconds()
		return r
	}
	tenant := s.admissionKey(rq.Actor)
	if err := s.sch.acquire(tenant, s.cfg.queueMax); err != nil {
		return res(&wres{ID: rq.ID, Over: "queue", QueueUS: time.Since(t0).Microseconds()})
	}
	defer s.sch.release(tenant)
	ch := s.tenantSlots(tenant)
	sl := <-ch // admission guarantees a free slot
	defer func() { ch <- sl }()
	queued := time.Since(t0)
	var copyAt time.Time
	if s.copy != nil {
		rq.DB, rq.Immutable, copyAt = s.copy.current()
		defer s.copy.done(rq.DB)
	}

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
	lines := make(chan wire, 64)
	quit := make(chan struct{})
	defer close(quit)
	go func(out *bufio.Reader) {
		total := 0
		send := func(w wire) bool {
			select {
			case lines <- w:
				return true
			case <-quit:
				return false
			}
		}
		for {
			line, err := out.ReadSlice('\n')
			total += len(line)
			if err == bufio.ErrBufferFull || total > s.cfg.wireBytes+64*1024 {
				send(wire{bytes: true})
				return
			}
			if err != nil {
				send(wire{err: err})
				return
			}
			var r wres
			if json.Unmarshal(line, &r) != nil {
				send(wire{err: errors.New("bad line")})
				return
			}
			if !send(wire{msg: &r}) || r.Done {
				return
			}
		}
	}(sl.out)
	var started time.Time
	var spawnUS int64
	var rows [][]string
	var header []string
	killAt := time.NewTimer(2 * time.Second) // start-up allowance
	defer killAt.Stop()
	var due time.Time
	kill := func(reason string) *wres {
		tk := time.Now()
		s.stop(sl)
		if os.Getenv("QS_DEBUG_KILL") != "" && !due.IsZero() {
			fmt.Fprintf(os.Stderr, "kill: timer late %.1f ms, reap %.1f ms\n", ms64(tk.Sub(due)), ms64(time.Since(tk)))
		}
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
		case w := <-lines:
			switch {
			case w.bytes:
				return kill("bytes")
			case w.err != nil:
				// The worker died without finishing: the kernel's OOM
				// killer (memory.max) or a crash.
				return kill("memory")
			}
			r := w.msg
			if r.Started {
				started = time.Now()
				spawnUS = started.Sub(tSpawn).Microseconds()
				killAt.Reset(s.deadline(rq) + s.cfg.margin)
				due = started.Add(s.deadline(rq) + s.cfg.margin)
				continue
			}
			if r.Row != nil {
				rows = append(rows, r.Row)
				continue
			}
			if r.Header != nil && !r.Done {
				header = r.Header
				continue
			}
			if s.model == "proc" {
				sl.cmd.Wait()
				sl.cmd = nil
			} else if !s.cfg.noRecycle && sl.cmd != nil && s.workerHeavy(sl, r) {
				s.stop(sl) // B9: start the next query from a fresh worker
			}
			r.Rows, r.Header = rows, header
			r.QueueUS, r.SpawnUS = queued.Microseconds(), spawnUS
			if !copyAt.IsZero() {
				// "now" is the copy's time, not the query's.
				r.Coverage += "; data as of " + copyAt.UTC().Format(time.RFC3339Nano)
			}
			return res(r)
		case <-killAt.C:
			return kill("time")
		}
	}
}

// workerHeavy: after a query, is the pool worker's memory above the recycle
// line? The cgroup's anonymous memory on Linux (page cache does not count),
// else the worker's own report of its resident memory.
func (s *supervisor) workerHeavy(sl *slot, r *wres) bool {
	lim := s.cfg.recycleMB << 20
	if sl.cg != nil {
		if a := sl.cg.anon(); a > 0 {
			if os.Getenv("QS_DEBUG_RECYCLE") != "" {
				fmt.Fprintf(os.Stderr, "recycle check: anon %d MB, worker rss %d MB, over=%s\n", a>>20, r.RSSKB>>10, r.Over)
			}
			return a > lim
		}
	}
	return r.RSSKB<<10 > lim
}

// ---- B7: an immutable read copy, refreshed every period ----

type readCopy struct {
	mu    sync.Mutex
	src   string
	dir   string
	gen   int
	path  string
	at    time.Time // when the current copy was started
	refs  map[string]int
	old   []string
	quit  chan struct{}
	wg    sync.WaitGroup
	Stats copyStats
}

type copyStats struct {
	Copies int
	CopyUS []int64
	Lag    time.Duration // age of the copy when a query starts, max
}

func startReadCopy(src string, period time.Duration) (*readCopy, error) {
	dir := filepath.Join(filepath.Dir(src), "readcopy")
	os.MkdirAll(dir, 0o755)
	rc := &readCopy{src: src, dir: dir, refs: map[string]int{}, quit: make(chan struct{})}
	if err := rc.refresh(); err != nil {
		return nil, err
	}
	rc.wg.Add(1)
	go func() {
		defer rc.wg.Done()
		t := time.NewTicker(period)
		defer t.Stop()
		for {
			select {
			case <-rc.quit:
				return
			case <-t.C:
				if err := rc.refresh(); err != nil {
					fmt.Fprintln(os.Stderr, "read copy:", err)
				}
			}
		}
	}()
	return rc, nil
}

// refresh: VACUUM INTO a new file from the live store (one short read
// transaction on it), then switch new queries to it. Old copies are removed
// when no query uses them.
func (rc *readCopy) refresh() error {
	rc.mu.Lock()
	rc.gen++
	p := filepath.Join(rc.dir, fmt.Sprintf("copy-%d.db", rc.gen))
	rc.mu.Unlock()
	t := time.Now()
	db, err := sql.Open("sqlite", "file:"+rc.src+"?mode=ro")
	if err != nil {
		return err
	}
	db.SetMaxOpenConns(1)
	_, err = db.Exec("VACUUM INTO " + q(p))
	db.Close()
	if err != nil {
		return err
	}
	rc.mu.Lock()
	defer rc.mu.Unlock()
	rc.Stats.Copies++
	rc.Stats.CopyUS = append(rc.Stats.CopyUS, time.Since(t).Microseconds())
	if rc.path != "" {
		rc.old = append(rc.old, rc.path)
	}
	rc.path = p
	rc.at = t
	rc.gc()
	return nil
}

func (rc *readCopy) gc() {
	var keep []string
	for _, o := range rc.old {
		if rc.refs[o] == 0 {
			os.Remove(o)
		} else {
			keep = append(keep, o)
		}
	}
	rc.old = keep
}

func (rc *readCopy) current() (string, bool, time.Time) {
	rc.mu.Lock()
	defer rc.mu.Unlock()
	rc.refs[rc.path]++
	return rc.path, true, rc.at
}

func (rc *readCopy) done(p string) {
	rc.mu.Lock()
	defer rc.mu.Unlock()
	rc.refs[p]--
	rc.gc()
}

func (rc *readCopy) stop() {
	close(rc.quit)
	rc.wg.Wait()
	rc.mu.Lock()
	defer rc.mu.Unlock()
	os.Remove(rc.path)
	for _, o := range rc.old {
		os.Remove(o)
	}
}
