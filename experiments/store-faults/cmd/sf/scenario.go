package main

// scenario: one run, end to end, inside the pod. It mounts faultfs over a
// fresh copy of a seed template, starts the member, drives the generator,
// fires timed faults, supervises the member, then stops everything, runs
// the checker and writes a summary. All times are seconds from the
// generator's start, which is when the member first leads.

import (
	"bufio"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"math/rand"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

type multiFlag []string

func (m *multiFlag) String() string     { return strings.Join(*m, ";") }
func (m *multiFlag) Set(v string) error { *m = append(*m, v); return nil }

type scen struct {
	self                     string
	run, tpl, base, mnt, ctl string
	ffsArgs                  []string
	addr, obs                string
	memberCPUs, ffsCPUs      string
	snapEvery                uint64
	crash                    string
	onExit                   string
	outage                   time.Duration
	afterCut                 []string
	dbCheck                  string
	t0                       time.Time
	started                  bool

	evMu   sync.Mutex
	events *os.File

	mu         sync.Mutex
	member     *exec.Cmd
	memberDone chan struct{}
	expectExit bool
	ffs        *exec.Cmd
	ffsDone    chan struct{}
	starts     int
	stopping   bool
	stealStop  chan struct{}
	stealStats *stealStats
}

func (s *scen) sec() float64 {
	if !s.started {
		return 0
	}
	return time.Since(s.t0).Seconds()
}

func (s *scen) event(kind string, kv ...any) {
	m := map[string]any{"t": s.sec(), "unix_ms": time.Now().UnixMilli(), "event": kind}
	for i := 0; i+1 < len(kv); i += 2 {
		m[fmt.Sprint(kv[i])] = kv[i+1]
	}
	b, _ := json.Marshal(m)
	s.evMu.Lock()
	s.events.Write(append(b, '\n'))
	s.evMu.Unlock()
	fmt.Printf("%7.2f %s %v\n", s.sec(), kind, kv)
}

func taskset(cpus string, args ...string) *exec.Cmd {
	if cpus == "" {
		return exec.Command(args[0], args[1:]...)
	}
	return exec.Command("taskset", append([]string{"-c", cpus}, args...)...)
}

func (s *scen) startFaultfs() error {
	args := append([]string{"faultfs", "-base", s.base, "-mount", s.mnt, "-ctl", s.ctl, "-log", filepath.Join(s.run, "synclog.tsv")}, s.ffsArgs...)
	c := taskset(s.ffsCPUs, append([]string{s.self}, args...)...)
	lf, _ := os.OpenFile(filepath.Join(s.run, "faultfs.out"), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	c.Stdout, c.Stderr = lf, lf
	if err := c.Start(); err != nil {
		return err
	}
	done := make(chan struct{})
	go func() { c.Wait(); lf.Close(); close(done) }()
	for i := 0; i < 200; i++ {
		if _, err := ctlSend(s.ctl, "stats"); err == nil {
			s.mu.Lock()
			s.ffs, s.ffsDone = c, done
			s.mu.Unlock()
			s.event("faultfs_up", "pid", c.Process.Pid)
			return nil
		}
		time.Sleep(50 * time.Millisecond)
	}
	return fmt.Errorf("faultfs did not come up; see faultfs.out")
}

func (s *scen) ctl1(cmd string) string {
	out, err := ctlSend(s.ctl, cmd)
	if err != nil {
		out = "error: " + err.Error()
	}
	s.event("ctl", "cmd", cmd, "reply", out)
	return out
}

// startMember starts the member and returns once it serves, or an error
// if it exits first.
func (s *scen) startMember(crash string) error {
	args := []string{s.self, "member", "-dir", s.mnt, "-addr", s.addr, "-observer", s.obs}
	if s.snapEvery > 0 {
		args = append(args, "-snapshot-every", strconv.FormatUint(s.snapEvery, 10))
	}
	if s.dbCheck != "" {
		args = append(args, "-db-check", s.dbCheck)
	}
	c := taskset(s.memberCPUs, args...)
	c.Env = append(os.Environ(), "GOMAXPROCS=4")
	if crash != "" {
		c.Env = append(c.Env, "NEXTGEN_CRASH="+crash)
	}
	of, _ := os.OpenFile(filepath.Join(s.run, "member.out"), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	c.Stdout, c.Stderr = of, of
	if err := c.Start(); err != nil {
		return err
	}
	done := make(chan struct{})
	s.mu.Lock()
	s.member, s.memberDone, s.expectExit = c, done, false
	s.starts++
	n := s.starts
	s.mu.Unlock()
	s.event("member_start", "pid", c.Process.Pid, "n", n, "crash", crash)
	go func() {
		err := c.Wait()
		of.Close()
		code := c.ProcessState.ExitCode()
		ws, _ := c.ProcessState.Sys().(syscall.WaitStatus)
		s.event("member_exit", "pid", c.Process.Pid, "code", code, "signal", ws.Signal().String(), "err", fmt.Sprint(err), "tail", tail(filepath.Join(s.run, "member.out"), 3))
		close(done)
	}()
	for {
		select {
		case <-done:
			return fmt.Errorf("member exited while starting")
		case <-time.After(100 * time.Millisecond):
		}
		if conn, err := net.DialTimeout("tcp", s.addr, 200*time.Millisecond); err == nil {
			conn.Close()
			s.event("member_serving", "pid", c.Process.Pid)
			return nil
		}
	}
}

func tail(path string, n int) string {
	b, _ := os.ReadFile(path)
	lines := strings.Split(strings.TrimSpace(string(b)), "\n")
	if len(lines) > n {
		lines = lines[len(lines)-n:]
	}
	return strings.Join(lines, " | ")
}

// supervise reacts to a member exit nobody asked for.
func (s *scen) supervise() {
	for {
		s.mu.Lock()
		done := s.memberDone
		s.mu.Unlock()
		<-done
		s.mu.Lock()
		expected, stopping := s.expectExit, s.stopping
		s.mu.Unlock()
		if stopping {
			return
		}
		if expected {
			// a cut or a planned restart: whoever caused it restarts it
			s.waitNewMember(done)
			continue
		}
		s.event("member_exit_unexpected", "policy", s.onExit)
		switch s.onExit {
		case "cut":
			s.powerCut("honest", 0, false)
		case "restart":
			time.Sleep(time.Second)
			s.restartMember()
		default:
			return
		}
	}
}

func (s *scen) waitNewMember(old chan struct{}) {
	for {
		s.mu.Lock()
		d, stopping := s.memberDone, s.stopping
		s.mu.Unlock()
		if d != old || stopping {
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
}

func (s *scen) restartMember() {
	// One attempt. A member that exits while starting is an unexpected exit,
	// and the supervisor's policy handles it, so two starts never race.
	s.mu.Lock()
	stopping := s.stopping
	s.mu.Unlock()
	if stopping {
		return
	}
	if err := s.startMember(""); err != nil {
		s.event("member_start_failed", "err", err.Error())
	}
}

// powerCut: faultfs kills the member and rolls back, then the outage,
// then a fresh mount and a restart.
func (s *scen) powerCut(mode string, seed int64, killFirst bool) {
	s.mu.Lock()
	s.expectExit = true
	pid := 0
	if s.member != nil && s.member.Process != nil {
		pid = s.member.Process.Pid
	}
	done := s.memberDone
	ffsDone := s.ffsDone
	s.mu.Unlock()
	cmd := fmt.Sprintf("cut %s seed=%d", mode, seed)
	if killFirst {
		cmd += fmt.Sprintf(" pid=%d", pid)
	}
	s.ctl1(cmd)
	<-done
	select {
	case <-ffsDone:
	case <-time.After(10 * time.Second):
		s.event("faultfs_slow_exit")
		syscall.Unmount(s.mnt, syscall.MNT_DETACH)
	}
	s.event("outage_begin", "secs", s.outage.Seconds())
	time.Sleep(s.outage)
	if err := s.startFaultfs(); err != nil {
		s.event("faultfs_restart_failed", "err", err.Error())
		return
	}
	s.event("power_back")
	for _, c := range s.afterCut {
		s.ctl1(c)
	}
	s.restartMember()
}

func (s *scen) post(path string) string {
	c := &http.Client{Timeout: 10 * time.Minute}
	resp, err := c.Post("http://"+s.addr+path, "text/plain", nil)
	if err != nil {
		return "error: " + err.Error()
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	return strings.TrimSpace(string(b))
}

func (s *scen) action(a string) {
	f := strings.Fields(a)
	switch f[0] {
	case "ctl":
		s.ctl1(strings.Join(f[1:], " "))
	case "cut":
		mode := "honest"
		var seed int64
		if len(f) > 1 {
			mode = f[1]
		}
		if len(f) > 2 {
			seed, _ = strconv.ParseInt(f[2], 10, 64)
		}
		s.event("cut", "mode", mode, "seed", seed)
		s.powerCut(mode, seed, true)
	case "kill9":
		s.mu.Lock()
		p := s.member.Process
		s.mu.Unlock()
		s.event("kill9", "pid", p.Pid)
		p.Signal(syscall.SIGKILL)
	case "snapshot":
		go func() {
			s.event("snapshot_begin")
			out := s.post("/snapshot")
			s.event("snapshot_end", "reply", out)
		}()
	case "steal":
		ratio, _ := strconv.ParseFloat(f[1], 64)
		secs, _ := strconv.ParseFloat(f[2], 64)
		s.mu.Lock()
		pid := s.member.Process.Pid
		s.mu.Unlock()
		s.event("steal_begin", "ratio", ratio, "secs", secs)
		go func() {
			st := steal(pid, ratio, time.Duration(secs*float64(time.Second)), func() int {
				s.mu.Lock()
				defer s.mu.Unlock()
				return s.member.Process.Pid
			})
			s.mu.Lock()
			s.stealStats = st
			s.mu.Unlock()
			s.event("steal_end", "stopped_s", st.Stopped.Seconds(), "total_s", st.Total.Seconds(), "ratio", st.Stopped.Seconds()/st.Total.Seconds(), "stops", st.Stops)
		}()
	case "hog":
		// hog CPUS N SECS NICE: N busy loops pinned to CPUS
		n, _ := strconv.Atoi(f[2])
		secs, _ := strconv.ParseFloat(f[3], 64)
		nice := "0"
		if len(f) > 4 {
			nice = f[4]
		}
		s.event("hog_begin", "cpus", f[1], "n", n, "secs", secs, "nice", nice)
		for i := 0; i < n; i++ {
			c := exec.Command("nice", "-n", nice, "taskset", "-c", f[1], s.self, "spin", fmt.Sprint(secs))
			c.Start()
			go c.Wait()
		}
	case "restart_stall":
		// 1e: a planned restart, and a stall that begins 1 s after the
		// new process starts.
		secs := f[1]
		s.mu.Lock()
		s.expectExit = true
		p, done := s.member.Process, s.memberDone
		s.mu.Unlock()
		s.event("restart_stall", "secs", secs)
		p.Signal(syscall.SIGKILL)
		<-done
		go func() {
			time.Sleep(time.Second)
			s.ctl1("stall " + secs)
		}()
		s.restartMember()
	case "renice":
		s.mu.Lock()
		pid := s.member.Process.Pid
		s.mu.Unlock()
		exec.Command("renice", "-n", f[1], "-p", strconv.Itoa(pid)).Run()
		s.event("renice", "nice", f[1])
	default:
		s.event("unknown_action", "a", a)
	}
}

func cgroupCPUStat() string {
	b, err := os.ReadFile("/proc/self/cgroup")
	if err != nil {
		return ""
	}
	p := ""
	for _, l := range strings.Split(string(b), "\n") {
		if strings.HasPrefix(l, "0::") {
			p = strings.TrimPrefix(l, "0::")
		}
	}
	c, err := os.ReadFile(filepath.Join("/sys/fs/cgroup", p, "cpu.stat"))
	if err != nil {
		c, _ = os.ReadFile("/sys/fs/cgroup/cpu.stat")
	}
	return strings.ReplaceAll(strings.TrimSpace(string(c)), "\n", "; ")
}

func scenarioMain(args []string) error {
	fs := flag.NewFlagSet("scenario", flag.ExitOnError)
	s := &scen{}
	fs.StringVar(&s.run, "run", "", "output directory")
	fs.StringVar(&s.tpl, "tpl", "", "seed template directory")
	fs.StringVar(&s.base, "base", "/mem/base", "faultfs base directory (memory-backed)")
	fs.StringVar(&s.mnt, "mnt", "/mem/mnt", "mount point")
	fs.StringVar(&s.addr, "addr", "127.0.0.1:7070", "member address")
	fs.StringVar(&s.memberCPUs, "member-cpus", "", "taskset list for the member")
	fs.StringVar(&s.ffsCPUs, "ffs-cpus", "", "taskset list for faultfs")
	fs.Uint64Var(&s.snapEvery, "snapshot-every", 0, "member's log snapshot period in entries")
	fs.StringVar(&s.dbCheck, "db-check", "", "the member's start check: full | quick | off (empty: its default)")
	fs.StringVar(&s.crash, "crash", "", "NEXTGEN_CRASH for the first start")
	fs.StringVar(&s.onExit, "on-exit", "restart", "on an unexpected member exit: cut | restart | stop")
	outage := fs.Float64("outage", 60, "seconds between a cut and power back")
	ffsArgs := fs.String("ffs", "", "faultfs flags, space separated")
	rate := fs.Float64("rate", 12, "base decisions a second")
	dur := fs.Float64("dur", 600, "seconds of load")
	grace := fs.Float64("grace", 90, "seconds to keep retrying after the load ends")
	size := fs.String("size", "homelab", "seed size (for instance and node counts)")
	gseed := fs.Int64("gseed", 1, "generator seed")
	thr := fs.Float64("thr", 50, "recovery p99 threshold in ms")
	lost := fs.Bool("lostflush", false, "checker in lost-flush mode")
	nocheck := fs.Bool("nocheck", false, "skip the checker")
	excl := fs.String("excl", "", "windows excluded from the p99, a:b,...")
	rampF := fs.String("ramp", "", "factor:stepSeconds:p99ms:minRatio (4b)")
	var at, win, after multiFlag
	fs.Var(&after, "after-cut", "faultfs command sent after each power back (repeatable)")
	fs.Var(&at, "at", "T:action (repeatable)")
	fs.Var(&win, "window", "from:to:rate:actor:op (repeatable)")
	fs.Parse(args)
	s.outage = time.Duration(*outage * float64(time.Second))
	s.afterCut = after
	s.self, _ = os.Executable()
	s.ctl = filepath.Join(filepath.Dir(s.base), "ffs.sock")
	if *ffsArgs != "" {
		s.ffsArgs = strings.Fields(*ffsArgs)
	}
	os.MkdirAll(s.run, 0o755)
	s.obs = filepath.Join(s.run, "observer.txt")
	var err error
	if s.events, err = os.Create(filepath.Join(s.run, "events.jsonl")); err != nil {
		return err
	}
	s.event("config", "args", strings.Join(args, " "), "cpustat_before", cgroupCPUStat())

	// A fresh copy of the template: durable as copied, before the mount.
	syscall.Unmount(s.mnt, syscall.MNT_DETACH)
	os.RemoveAll(s.base)
	os.RemoveAll(filepath.Join(filepath.Dir(s.base), ".ffstash"))
	os.MkdirAll(s.mnt, 0o755)
	if out, err := exec.Command("cp", "-a", s.tpl, s.base).CombinedOutput(); err != nil {
		return fmt.Errorf("copy template: %v %s", err, out)
	}
	if err := s.startFaultfs(); err != nil {
		return err
	}
	if err := s.startMember(s.crash); err != nil {
		s.event("first_start_failed")
	}
	sz := seedSizes[*size]
	cfg := genCfg{Addr: s.addr, Rate: *rate, Dur: time.Duration(*dur * float64(time.Second)), Grace: time.Duration(*grace * float64(time.Second)),
		Instances: sz.instances, Nodes: sz.nodes, Seed: *gseed}
	for _, w := range win {
		p := strings.Split(w, ":")
		var rw rateWindow
		rw.From, _ = strconv.ParseFloat(p[0], 64)
		rw.To, _ = strconv.ParseFloat(p[1], 64)
		rw.Rate, _ = strconv.ParseFloat(p[2], 64)
		rw.Actor, rw.Op = p[3], p[4]
		cfg.Windows = append(cfg.Windows, rw)
	}
	g := newGenerator(cfg)
	if *rampF != "" {
		p := strings.Split(*rampF, ":")
		fac, _ := strconv.ParseFloat(p[0], 64)
		step, _ := strconv.ParseFloat(p[1], 64)
		p99lim, _ := strconv.ParseFloat(p[2], 64)
		minRatio, _ := strconv.ParseFloat(p[3], 64)
		cfg.Ramp = &ramp{Factor: fac, Step: time.Duration(step * float64(time.Second))}
		g.cfg.Ramp = cfg.Ramp
		cfg.Ramp.stop = func(cur float64) bool {
			// Judge the step just finished: the decisions intended in it.
			from := s.sec() - step
			recs := g.snapshotSince(from, s.sec())
			var lat []float64
			replied := 0
			for _, r := range recs {
				if r.Replied >= 0 {
					replied++
					lat = append(lat, r.Replied-r.Intended)
				}
			}
			p99 := pct(lat, 0.99)
			ratio := float64(replied) / float64(max(1, len(recs)))
			s.event("ramp_step", "rate", cur, "offered", len(recs), "replied", replied, "p99_ms", p99, "ratio", ratio)
			return p99 > p99lim || ratio < minRatio
		}
	}

	s.t0 = time.Now()
	s.started = true
	s.event("load_begin", "rate", *rate)
	go s.supervise()
	go s.statusLoop()
	for _, a := range at {
		t, act, _ := strings.Cut(a, ":")
		ts, _ := strconv.ParseFloat(t, 64)
		go func(ts float64, act string) {
			time.Sleep(time.Until(s.t0.Add(time.Duration(ts * float64(time.Second)))))
			s.action(act)
		}(ts, act)
	}
	g.run(s.t0)
	s.event("load_end")

	// Stop.
	s.mu.Lock()
	s.stopping = true
	s.expectExit = true
	mem, mdone := s.member, s.memberDone
	s.mu.Unlock()
	if mem != nil && mem.ProcessState == nil {
		mem.Process.Signal(syscall.SIGCONT)
		mem.Process.Signal(syscall.SIGTERM)
		select {
		case <-mdone:
		case <-time.After(60 * time.Second):
			s.event("member_stop_timeout")
			mem.Process.Kill()
			<-mdone
		}
	}
	s.ctl1("stats")
	s.ctl1("quit")
	s.mu.Lock()
	fd := s.ffsDone
	s.mu.Unlock()
	select {
	case <-fd:
	case <-time.After(10 * time.Second):
		syscall.Unmount(s.mnt, syscall.MNT_DETACH)
	}
	g.writeLog(filepath.Join(s.run, "reqlog.csv.gz"))
	s.event("stopped", "cpustat_after", cgroupCPUStat())

	if !*nocheck {
		rep := runCheck(s.base, filepath.Join(s.run, "reqlog.csv.gz"), s.obs, filepath.Join(filepath.Dir(s.base), "chk"), *lost)
		b, _ := json.MarshalIndent(rep, "", "  ")
		os.WriteFile(filepath.Join(s.run, "check.json"), b, 0o644)
		s.event("check", "pass", rep.Pass, "problems", len(rep.Problems))
	}
	if err := summarize(s.run, *thr, *excl); err != nil {
		s.event("summary_error", "err", err.Error())
	}
	s.events.Close()
	// Keep the result small: compress the per-sync log.
	exec.Command("gzip", "-f", filepath.Join(s.run, "synclog.tsv")).Run()
	return nil
}

func (g *generator) snapshotSince(from, to float64) []reqRec {
	g.mu.Lock()
	defer g.mu.Unlock()
	var out []reqRec
	for _, r := range g.recs {
		if r.Intended >= from*1000 && r.Intended < to*1000 {
			out = append(out, *r)
		}
	}
	return out
}

// statusLoop records the member's status every second.
func (s *scen) statusLoop() {
	f, _ := os.Create(filepath.Join(s.run, "status.csv"))
	defer f.Close()
	w := bufio.NewWriter(f)
	fmt.Fprintln(w, "t,applied,last,first,snapshot,wal_frames,wal_peak,ckpt_bg,ckpt_apply,raw")
	c := &http.Client{Timeout: 900 * time.Millisecond}
	for range time.Tick(time.Second) {
		s.mu.Lock()
		stop := s.stopping
		s.mu.Unlock()
		if stop {
			w.Flush()
			return
		}
		resp, err := c.Get("http://" + s.addr + "/status")
		if err != nil {
			fmt.Fprintf(w, "%.1f,,,,,,,,,unreachable\n", s.sec())
			continue
		}
		var st map[string]any
		json.NewDecoder(resp.Body).Decode(&st)
		resp.Body.Close()
		extra := []string{}
		for _, k := range []string{"WALRestarts", "CheckpointsRestart", "CheckpointsBackstop", "DBSyncs", "DBCheck", "DBCheckTime", "DBDamage"} {
			if v, ok := st[k]; ok {
				extra = append(extra, fmt.Sprintf("%s=%v", k, v))
			}
		}
		fmt.Fprintf(w, "%.1f,%v,%v,%v,%v,%v,%v,%v,%v,%s\n", s.sec(), st["Applied"], st["LastIndex"], st["FirstIndex"], st["Snapshot"], st["WALFrames"], st["WALPeak"], st["CheckpointsBackground"], st["CheckpointsApplyLoop"], strings.Join(extra, " "))
		w.Flush()
	}
}

// ---------- steal ----------

type stealStats struct {
	Stopped, Total time.Duration
	Stops          int
}

// steal stops and continues the member: stopped a fraction ratio of the
// time, in stops of 2 to 20 ms drawn at random.
func steal(pid int, ratio float64, dur time.Duration, curPid func() int) *stealStats {
	r := rand.New(rand.NewSource(42))
	st := &stealStats{}
	start := time.Now()
	for time.Since(start) < dur {
		p := curPid()
		stop := time.Duration((2 + r.Float64()*18) * float64(time.Millisecond))
		run := time.Duration(float64(stop) * (1 - ratio) / ratio)
		t := time.Now()
		syscall.Kill(p, syscall.SIGSTOP)
		time.Sleep(stop)
		syscall.Kill(p, syscall.SIGCONT)
		st.Stopped += time.Since(t)
		st.Stops++
		time.Sleep(run)
	}
	st.Total = time.Since(start)
	return st
}

func spinMain(args []string) error {
	secs, _ := strconv.ParseFloat(args[0], 64)
	end := time.Now().Add(time.Duration(secs * float64(time.Second)))
	x := 0
	for time.Now().Before(end) {
		for i := 0; i < 1000000; i++ {
			x += i
		}
	}
	_ = x
	return nil
}
