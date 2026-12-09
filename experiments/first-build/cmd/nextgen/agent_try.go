//go:build linux

package main

// `nextgen agent try` (hidden) runs one image under runsc with a memory size
// and ports, with no control plane, and probes it (plans/stage4.md, slice 1).
// `try --adopt` adopts what an earlier, killed try left behind.

import (
	"flag"
	"fmt"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/agent/image"
	"github.com/oldsj/k8s-nextgen/internal/agent/netns"
	"github.com/oldsj/k8s-nextgen/internal/agent/sandbox"
	"github.com/oldsj/k8s-nextgen/internal/agent/state"
)

func runAgent(args []string) int {
	if len(args) > 0 && args[0] == "try" {
		return agentTry(args[1:])
	}
	fmt.Fprintln(os.Stderr, "nextgen agent: the agent itself is not built yet (stage 4, slice 4)")
	return exitError
}

type listFlag []string

func (l *listFlag) String() string     { return strings.Join(*l, ",") }
func (l *listFlag) Set(s string) error { *l = append(*l, s); return nil }

// tryEnv is what a try run needs besides the record.
type tryEnv struct {
	d      *state.Dir
	rs     sandbox.Runsc
	node   netip.Addr
	grace  time.Duration
	probes bool
}

var instanceName = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,40}$`)

func agentTry(args []string) int {
	fs := flag.NewFlagSet("agent try", flag.ContinueOnError)
	dir := fs.String("dir", "/var/tmp/ng-try", "state directory")
	ref := fs.String("image", "busybox:1.37", "image reference")
	cacheDir := fs.String("image-cache", "", "OCI layout shared across runs (default DIR/images)")
	memMiB := fs.Int("memory", 64, "memory size in MiB, the sandbox's own memory included")
	portList := fs.String("ports", "", "comma-separated TCP ports to probe")
	inst := fs.String("instance", "try", "instance name")
	gen := fs.Uint64("generation", 1, "generation")
	hold := fs.Duration("hold", 0, "keep the execution this long after ready (or after adoption), then stop it")
	within := fs.Duration("ready-within", 15*time.Second, "give up waiting for ready after this")
	grace := fs.Duration("stop-grace", 5*time.Second, "TERM to KILL")
	prefix := fs.String("prefix", "fd6e:6774:7279::/48", "cluster prefix; the control plane gives it in a later slice")
	pool := fs.String("ipv4-pool", "10.89.0.0/24", "node-local IPv4 pool")
	runscPath := fs.String("runsc", "runsc", "runsc binary")
	overlay := fs.String("overlay2", "", "runsc --overlay2 value (default: runsc's own)")
	adopt := fs.Bool("adopt", false, "adopt what an earlier try left behind")
	machine := fs.String("machine-id", "", "test hook: the machine ID")
	var env listFlag
	fs.Var(&env, "env", "KEY=VALUE, repeatable")
	if err := fs.Parse(args); err != nil {
		return exitError
	}
	if *machine != "" && os.Getenv("NEXTGEN_TEST_HOOKS") != "1" {
		fmt.Fprintln(os.Stderr, "agent try: --machine-id needs NEXTGEN_TEST_HOOKS=1")
		return exitError
	}
	if os.Geteuid() != 0 {
		fmt.Fprintln(os.Stderr, "agent try: runs as root")
		return exitError
	}
	d, err := state.Open(*dir, *machine)
	if err != nil {
		fmt.Fprintln(os.Stderr, "agent try:", err)
		if strings.Contains(err.Error(), state.ErrOtherMachine.Error()) {
			return 4
		}
		return exitError
	}
	defer d.Close()
	rp, err := lookPath(*runscPath)
	if err != nil {
		fmt.Fprintln(os.Stderr, "agent try:", err)
		return exitError
	}
	pfx, err := netip.ParsePrefix(*prefix)
	if err != nil || pfx.Bits() != 48 || !pfx.Addr().Is6() {
		fmt.Fprintln(os.Stderr, "agent try: --prefix must be an IPv6 /48")
		return exitError
	}
	pl, err := netip.ParsePrefix(*pool)
	if err != nil || !pl.Addr().Is4() {
		fmt.Fprintln(os.Stderr, "agent try: --ipv4-pool must be an IPv4 prefix")
		return exitError
	}
	te := &tryEnv{d: d, rs: sandbox.Runsc{Path: rp, Root: sandbox.Root},
		node: netns.Addr(pfx, 0, "try-node"), grace: *grace, probes: true}
	if *adopt {
		return te.adopt(*hold)
	}

	if !instanceName.MatchString(*inst) {
		fmt.Fprintln(os.Stderr, "agent try: --instance must match", instanceName)
		return exitError
	}
	var ports []int
	for _, p := range strings.Split(*portList, ",") {
		if p = strings.TrimSpace(p); p == "" {
			continue
		}
		n, err := strconv.Atoi(p)
		if err != nil || n < 1 || n > 65535 {
			fmt.Fprintf(os.Stderr, "agent try: bad port %q\n", p)
			return exitError
		}
		ports = append(ports, n)
	}
	cache := image.Cache{Dir: *cacheDir}
	if cache.Dir == "" {
		cache.Dir = filepath.Join(*dir, "images")
	}
	id := state.ExecID(*inst, *gen)
	if old, err := state.ReadRecord(d.ExecDir(id)); err == nil && old.Phase != state.Preparing {
		fmt.Fprintf(os.Stderr, "agent try: %s was started before (phase %s); an execution starts at most once\n", id, old.Phase)
		return exitError
	}
	ns, veth := netns.Names(id)
	runscArgs := []string{"--network=sandbox"}
	if *overlay != "" {
		runscArgs = append(runscArgs, "--overlay2="+*overlay)
	}
	r := &state.Record{
		ID: id, Instance: *inst, Generation: *gen, Phase: state.Preparing,
		Image: *ref, Args: fs.Args(), Env: env, Memory: int64(*memMiB) << 20, Ports: ports,
		Address: netns.Addr(pfx, 1, *inst).String(), NetNS: ns, Veth: veth,
		Cgroup: sandbox.CgroupPath(id), Bundle: filepath.Join(d.ExecDir(id), "bundle"),
		Runsc: rp, RunscRoot: sandbox.Root, RunscArgs: runscArgs, CreatedBoot: state.BootNanos(),
	}
	t0 := time.Now()
	if err := te.prepare(r, cache, pfx, pl); err != nil {
		fmt.Fprintln(os.Stderr, "agent try: prepare:", err)
		te.cleanup(r)
		return exitError
	}
	prepMs := time.Since(t0).Milliseconds()
	launched := time.Now()
	pid, start, err := sandbox.StartSupervisor(d.ExecDir(id), false)
	if err != nil {
		fmt.Fprintln(os.Stderr, "agent try: supervisor:", err)
		te.cleanup(r)
		return exitError
	}
	r.Phase, r.SupervisorPID, r.SupervisorStart, r.StartedBoot = state.Started, pid, start, state.BootNanos()
	if err := d.WriteRecord(r); err != nil {
		fmt.Fprintln(os.Stderr, "agent try:", err)
	}
	fmt.Printf("started %s (digest %s, prepared in %d ms, supervisor %d, address %s, ipv4 %s)\n",
		id, short(r.Digest), prepMs, pid, r.Address, r.IPv4)
	x := &execution{r: r, launched: launched}
	rc := te.watch(x, *within, *hold)
	return rc
}

func lookPath(p string) (string, error) {
	if strings.Contains(p, "/") {
		return filepath.Abs(p)
	}
	for _, d := range filepath.SplitList(os.Getenv("PATH")) {
		c := filepath.Join(d, p)
		if st, err := os.Stat(c); err == nil && !st.IsDir() {
			return c, nil
		}
	}
	return "", fmt.Errorf("%s not found in PATH", p)
}

func short(digest string) string {
	if len(digest) > 19 {
		return digest[:19]
	}
	return digest
}

// prepare runs steps 1 to 4 of "Running an execution".
func (te *tryEnv) prepare(r *state.Record, cache image.Cache, pfx, pool netip.Prefix) error {
	if err := te.d.WriteRecord(r); err != nil {
		return err
	}
	if err := sandbox.EnsureParent(); err != nil {
		return err
	}
	if err := sandbox.CreateCgroup(r.ID, r.Memory); err != nil {
		return err
	}
	v4, err := te.d.AllocIPv4(pool, r.Instance)
	if err != nil {
		return err
	}
	r.IPv4 = v4.String()
	if err := te.d.WriteRecord(r); err != nil {
		return err
	}
	if err := netns.NodeSetup(te.node); err != nil {
		return err
	}
	if err := netns.Setup(netns.Config{NS: r.NetNS, Veth: r.Veth, Prefix: pfx, Node: te.node,
		Addr: netip.MustParseAddr(r.Address), IPv4: v4, Gateway4: pool.Masked().Addr().Next()}); err != nil {
		return err
	}
	dg, _, err := cache.Pull(r.Image)
	if err != nil {
		return err
	}
	r.Digest = dg
	if err := cache.Unpack(r.Image, r.Bundle); err != nil {
		return err
	}
	hosts := fmt.Sprintf("127.0.0.1\tlocalhost\n::1\tlocalhost\n%s\t%s\n", r.Address, r.Instance)
	return sandbox.PatchSpec(r.Bundle, sandbox.SpecOptions{Args: r.Args, Env: r.Env, Hostname: r.Instance,
		NetNS: netns.Path(r.NetNS), Cgroup: r.Cgroup, Memory: r.Memory, Hosts: hosts})
}

// execution is one execution being watched.
type execution struct {
	r        *state.Record
	launched time.Time
	oom      []oomSample
	readyAt  time.Time
}

type oomSample struct {
	boot  int64
	count int64
}

const (
	pollEvery  = 200 * time.Millisecond
	probeEvery = 100 * time.Millisecond // try probes faster than the agent's 1 s, to measure
	minUp      = time.Second
)

// watch waits for ready or the exit, holds, then stops and cleans up.
func (te *tryEnv) watch(x *execution, within, hold time.Duration) int {
	dir := te.d.ExecDir(x.r.ID)
	var firstAccept time.Duration
	lastPoll, lastProbe := time.Time{}, time.Time{}
	var holdEnd time.Time
	for {
		now := time.Now()
		if e, _ := state.ReadExit(dir); e != nil {
			te.poll(x)
			te.printExit(x, e)
			te.cleanup(x.r)
			if x.readyAt.IsZero() || e.Code != 0 {
				return exitError
			}
			return exitOK
		}
		if now.Sub(lastPoll) >= pollEvery {
			te.poll(x)
			lastPoll = now
		}
		if x.readyAt.IsZero() && now.Sub(lastProbe) >= probeEvery {
			lastProbe = now
			// 100 ms, not the agent's 500 ms: a probe sent before the
			// netstack is up waits out its whole timeout.
			ok := te.probeV6(x.r, 100*time.Millisecond)
			if ok && firstAccept == 0 {
				firstAccept = time.Since(x.launched)
			}
			if ok && time.Since(x.launched) >= minUp {
				x.readyAt = time.Now()
				m := sandbox.ReadMem(x.r.ID)
				fmt.Printf("ready after %d ms (ports first accepted after %d ms; ipv4 accepting: %v)\n",
					x.readyAt.Sub(x.launched).Milliseconds(), firstAccept.Milliseconds(), te.probeV4(x.r))
				fmt.Printf("memory at ready: current %s, peak %s, max %s, swap.max %d, oom_kill %d\n",
					mib(m.Current), mib(m.Peak), mib(m.Max), m.Swap, m.OOMKill)
				x.r.EverReady = true
				te.d.WriteRecord(x.r)
				holdEnd = x.readyAt.Add(hold)
			}
		}
		if x.readyAt.IsZero() && time.Since(x.launched) > within {
			fmt.Printf("not ready after %s\n", within)
			return te.stopAndReport(x, exitError)
		}
		if !x.readyAt.IsZero() && !time.Now().Before(holdEnd) {
			if hold > 0 {
				te.printHeld(x)
			}
			return te.stopAndReport(x, exitOK)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

func (te *tryEnv) printHeld(x *execution) {
	m := sandbox.ReadMem(x.r.ID)
	ready := te.probeV6(x.r, 500*time.Millisecond)
	fmt.Printf("held %s: ready %v, current %s, peak %s, oom_kill %d, anon %s, file %s, shmem %s, kernel %s\n",
		time.Since(x.readyAt).Round(time.Second), ready, mib(m.Current), mib(m.Peak), m.OOMKill,
		mib(m.Stat["anon"]), mib(m.Stat["file"]), mib(m.Stat["shmem"]), mib(m.Stat["kernel"]))
	if ms := time.Since(x.readyAt).Milliseconds(); ready && ms > x.r.MaxReadyMs {
		x.r.MaxReadyMs = ms
		te.d.WriteRecord(x.r)
	}
}

func (te *tryEnv) poll(x *execution) {
	m := sandbox.ReadMem(x.r.ID)
	if m.OK {
		x.oom = append(x.oom, oomSample{state.BootNanos(), m.OOMKill})
	}
}

// stopAndReport stops the execution, prints its exit and cleans up.
func (te *tryEnv) stopAndReport(x *execution, rc int) int {
	e := te.stop(x.r)
	if e == nil {
		fmt.Printf("%s: no exit recorded after stop\n", x.r.ID)
		te.cleanup(x.r)
		return exitError
	}
	te.printExit(x, e)
	te.cleanup(x.r)
	return rc
}

// stop: TERM, KILL after the grace, then delete. It waits for exit.json.
func (te *tryEnv) stop(r *state.Record) *state.Exit {
	dir := te.d.ExecDir(r.ID)
	wait := func(d time.Duration) *state.Exit {
		for end := time.Now().Add(d); time.Now().Before(end); time.Sleep(50 * time.Millisecond) {
			if e, _ := state.ReadExit(dir); e != nil {
				return e
			}
		}
		return nil
	}
	if e, _ := state.ReadExit(dir); e != nil {
		return e
	}
	te.rs.Kill(r.ID, "TERM")
	e := wait(te.grace)
	if e == nil {
		te.rs.Kill(r.ID, "KILL")
		e = wait(3 * time.Second)
	}
	te.rs.Delete(r.ID)
	return e
}

// printExit prints the exit. oom_killed needs both: SIGKILL, and oom_kill
// above what it was one poll before the end.
func (te *tryEnv) printExit(x *execution, e *state.Exit) {
	var base int64
	for _, s := range x.oom {
		if s.boot <= e.EndBoot-int64(2*pollEvery) {
			base = s.count
		}
	}
	tail := ""
	if e.Signal == 9 && e.OOMKill > base {
		tail = " oom_killed"
	}
	if e.LostStatus {
		tail += " lost_status (" + e.Error + ")"
	}
	fmt.Printf("exited %s: code %d signal %d oom_kill %d peak %s%s\n", x.r.ID, e.Code, e.Signal, e.OOMKill, mib(e.Peak), tail)
	for _, l := range lastLines(filepath.Join(te.d.ExecDir(x.r.ID), "log"), 3) {
		fmt.Printf("  | %s\n", l)
	}
}

// cleanup removes the namespace, the cgroup and the bundle, caps the log at
// 1 MiB and marks the record ended. The record, exit.json and log stay.
func (te *tryEnv) cleanup(r *state.Record) {
	te.rs.Delete(r.ID)
	netns.Teardown(r.NetNS, r.Veth)
	for i := 0; i < 50; i++ {
		if err := sandbox.RemoveCgroup(r.ID); err == nil || os.IsNotExist(err) {
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	os.RemoveAll(r.Bundle)
	capLog(filepath.Join(te.d.ExecDir(r.ID), "log"), 1<<20)
	r.Phase = state.Ended // a preparing record is not started later either
	te.d.WriteRecord(r)
}

// adopt follows "Adoption, when the agent starts", step 2, without a
// control plane: try acts as if welcomed, so it removes orphans at once.
func (te *tryEnv) adopt(hold time.Duration) int {
	recs, err := te.d.Records()
	if err != nil {
		fmt.Fprintln(os.Stderr, "agent try --adopt:", err)
		return exitError
	}
	listed, err := te.rs.List()
	if err != nil {
		fmt.Fprintln(os.Stderr, "agent try --adopt:", err)
	}
	var live []*execution
	known := map[string]bool{}
	running, exited, dropped, orphans := 0, 0, 0, 0
	for _, r := range recs {
		if r.Phase == state.Ended {
			continue
		}
		dir := te.d.ExecDir(r.ID)
		e, _ := state.ReadExit(dir)
		st := ""
		if e == nil {
			st = te.rs.State(r.ID)
		}
		x := &execution{r: r, launched: time.Now()}
		switch {
		case e != nil:
			exited++
			te.printExit(x, e)
			te.cleanup(r)
		case r.Phase == state.Started && st == "running" && sandbox.SupervisorAlive(r):
			running++
			known[r.ID] = true
			fmt.Printf("%s running, supervisor %d alive, ready %v\n", r.ID, r.SupervisorPID, te.probeV6(r, 500*time.Millisecond))
			live = append(live, x)
		case r.Phase == state.Started && st == "running":
			pid, start, err := sandbox.StartSupervisor(dir, true)
			if err != nil {
				fmt.Fprintf(os.Stderr, "%s: supervise --wait: %v\n", r.ID, err)
				continue
			}
			r.SupervisorPID, r.SupervisorStart = pid, start
			te.d.WriteRecord(r)
			running++
			known[r.ID] = true
			fmt.Printf("%s running, supervisor lost: supervise --wait %d, ready %v\n", r.ID, pid, te.probeV6(r, 500*time.Millisecond))
			live = append(live, x)
		case r.Phase == state.Preparing:
			fmt.Printf("%s was preparing: cleaned up\n", r.ID)
			te.cleanup(r)
		default:
			dropped++
			m := sandbox.ReadMem(r.ID)
			fmt.Printf("%s dropped: started, no container (runsc state %q), no exit; oom_kill %d\n", r.ID, st, m.OOMKill)
			te.cleanup(r)
		}
	}
	// Orphans: this stage's names with no live record.
	for _, id := range listed {
		if !known[id] {
			if te.rs.Delete(id) == nil {
				orphans++
				fmt.Printf("orphan container %s removed\n", id)
			}
		}
	}
	liveNames := map[string]bool{}
	for _, x := range live {
		liveNames[x.r.NetNS], liveNames[x.r.Veth] = true, true
	}
	nss, veths := netns.Ours()
	for _, n := range nss {
		if !liveNames[n] {
			netns.Teardown(n, "ngh"+strings.TrimPrefix(n, "ng-"))
			orphans++
			fmt.Printf("orphan namespace %s removed\n", n)
		}
	}
	for _, v := range veths {
		if !liveNames[v] {
			if _, err := os.Stat("/sys/class/net/" + v); err == nil {
				netns.Teardown("ng-"+strings.TrimPrefix(v, "ngh"), v)
				orphans++
				fmt.Printf("orphan veth %s removed\n", v)
			}
		}
	}
	for _, c := range sandbox.Cgroups() {
		if !known[c] && sandbox.RemoveCgroup(c) == nil {
			orphans++
			fmt.Printf("orphan cgroup %s removed\n", c)
		}
	}
	fmt.Printf("adopted %d running, %d exited, %d dropped, %d orphans removed\n", running, exited, dropped, orphans)

	end := time.Now().Add(hold)
	for len(live) > 0 && time.Now().Before(end) {
		next := live[:0]
		for _, x := range live {
			if e, _ := state.ReadExit(te.d.ExecDir(x.r.ID)); e != nil {
				te.printExit(x, e)
				te.cleanup(x.r)
				continue
			}
			te.poll(x)
			next = append(next, x)
		}
		live = next
		time.Sleep(pollEvery)
	}
	for _, x := range live {
		te.stopAndReport(x, exitOK)
	}
	return exitOK
}

func (te *tryEnv) probeV6(r *state.Record, timeout time.Duration) bool {
	a, err := netip.ParseAddr(r.Address)
	if err != nil {
		return false
	}
	return probeAll(a, r.Ports, timeout)
}

func (te *tryEnv) probeV4(r *state.Record) bool {
	a, err := netip.ParseAddr(r.IPv4)
	if err != nil {
		return false
	}
	return probeAll(a, r.Ports, 500*time.Millisecond)
}

// probeAll: a TCP handshake at every port. No ports: true.
func probeAll(a netip.Addr, ports []int, timeout time.Duration) bool {
	for _, p := range ports {
		c, err := net.DialTimeout("tcp", netip.AddrPortFrom(a, uint16(p)).String(), timeout)
		if err != nil {
			return false
		}
		c.Close()
	}
	return true
}

func mib(b int64) string {
	if b < 0 {
		return "max"
	}
	return fmt.Sprintf("%.1fMiB", float64(b)/(1<<20))
}

func lastLines(path string, n int) []string {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	ls := strings.Split(strings.TrimRight(string(b), "\n"), "\n")
	if len(ls) == 1 && ls[0] == "" {
		return nil
	}
	if len(ls) > n {
		ls = ls[len(ls)-n:]
	}
	for i, l := range ls {
		if len(l) > 200 {
			ls[i] = l[:200]
		}
	}
	return ls
}

// capLog keeps the last max bytes of the log.
func capLog(path string, max int64) {
	st, err := os.Stat(path)
	if err != nil || st.Size() <= max {
		return
	}
	f, err := os.Open(path)
	if err != nil {
		return
	}
	buf := make([]byte, max)
	f.ReadAt(buf, st.Size()-max)
	f.Close()
	state.WriteFile(path, buf, 0o600)
}
