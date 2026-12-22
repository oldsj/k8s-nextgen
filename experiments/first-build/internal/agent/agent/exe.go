//go:build linux

package agent

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/agent/image"
	"github.com/oldsj/k8s-nextgen/internal/agent/netns"
	"github.com/oldsj/k8s-nextgen/internal/agent/outlog"
	"github.com/oldsj/k8s-nextgen/internal/agent/probe"
	"github.com/oldsj/k8s-nextgen/internal/agent/sandbox"
	"github.com/oldsj/k8s-nextgen/internal/agent/state"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

// The agent's fixed times (plans/stage4.md, "Readiness" and "Memory"). They are never scaled.
const (
	pollEvery   = 200 * time.Millisecond
	minUp       = time.Second
	probeFresh  = 2 * time.Second
	listenEvery = 5 * time.Second
	checkEvery  = time.Second // the supervisor's liveness
	oomSettle   = time.Second // a kill counts as a child's once the sandbox outlives it this long
)

// exe is one execution. Its fields are guarded by the agent's mutex; its goroutine (run) is the
// only writer of the machine for it.
type exe struct {
	ag  *Agent
	a   nodeproto.Assignment
	id  string
	dir string
	r   *state.Record
	// group is the cgroup group of the execution's tenant (sandbox.Group): "" when the session
	// that sent it speaks a protocol below nodeproto.TenantSince, which keeps the layout before.
	group string

	state      string // pulling, running, exited, failed, stopped
	pullErr    string
	startErr   string
	exit       *nodeproto.Exit
	output     []string
	digest     string
	startBoot  int64 // the boot clock at launch
	endBoot    int64
	ports      []probe.Result
	probeBoot  int64 // when the last probe finished
	readyBoot  int64 // since when ready, continuously; 0 when not ready
	everReady  bool
	maxReadyMs int64
	listening  []int
	oomBase    int64 // oom_kill when this agent first saw the execution
	oomCount   int64 // the latest oom_kill
	oomPrev    int64 // oom_kill before the latest rise
	oomBoot    int64 // the boot clock at the last rise
	samples    []oomSample
	limit      int64
	peak       int64
	ended      bool // ended and cleaned up
	endSent    bool // a sent report showed it ended
	adopted    bool
	hostsMu    sync.Mutex // one hosts writer at a time
	unclean    bool       // ended at adoption; cleaned up after the welcome
	volMissing ident.ID   // a volume it attaches could not be made or mounted
	volErr     string
	filePath   string // a declared file that could not be delivered (R0114), and why
	fileErr    string

	// after holds the done channel of each earlier generation of the instance still running
	// when this one was made; it starts once every one is closed. Only the channels are kept: a
	// pointer to the previous execution kept every generation in memory, each holding its last
	// lines and its assignment (plans/home-trial.md, "Where the memory goes").
	after []<-chan struct{}
	// pending is set for an execution made while the instance's current one runs: it is the
	// agent's next for the instance, reported in place of the current one, and it pulls and
	// unpacks its image before the current one is asked to stop (handover.go;
	// plans/one-application.md, decision 9).
	pending bool
	stopc   chan struct{}
	stopOn  bool
	done    chan struct{}
}

type oomSample struct{ boot, count int64 }

func (ag *Agent) newExe(a nodeproto.Assignment, after []<-chan struct{}) *exe {
	id := ExecID(a.Instance, a.Generation)
	return &exe{ag: ag, a: a, id: id, dir: ag.d.ExecDir(id), state: "pulling",
		group: sandbox.Group(a.Tenant, ag.proto >= nodeproto.TenantSince),
		limit: a.Memory, after: after, stopc: make(chan struct{}), done: make(chan struct{})}
}

// gone says whether the execution's goroutine has ended.
func (x *exe) gone() bool {
	select {
	case <-x.done:
		return true
	default:
		return false
	}
}

// requestStop asks the execution to stop; the caller holds the mutex.
func (x *exe) requestStop() {
	if !x.stopOn {
		x.stopOn = true
		close(x.stopc)
	}
}

// toldToStop reads, under the mutex, whether the execution was asked to stop.
func (x *exe) toldToStop() bool {
	x.ag.mu.Lock()
	defer x.ag.mu.Unlock()
	return x.stopOn
}

func (x *exe) running() bool { return x.state == "running" }

func (x *exe) set(f func()) {
	x.ag.mu.Lock()
	f()
	x.ag.mu.Unlock()
	x.ag.poke()
}

// execution is the execution's report; the caller holds the mutex.
func (x *exe) execution(now int64) nodeproto.Execution {
	e := nodeproto.Execution{Instance: x.a.Instance, Generation: x.a.Generation, State: x.state,
		PortsAccepting: []nodeproto.PortResult{}, Listening: []int{}, Output: []string{},
		MemoryLimit: x.limit, MemoryPeak: x.peak, PullError: x.pullErr, StartError: x.startErr,
		ImageDigest: x.digest, Address: x.a.Address, EverReady: x.everReady, MaxReadyForMs: x.maxReadyMs,
		Exit: x.exit, VolumeMissing: x.volMissing, VolumeError: x.volErr, FilePath: x.filePath, FileError: x.fileErr}
	if x.r != nil {
		e.Address, e.IPv4 = x.r.Address, x.r.IPv4
	}
	e.Output = append(e.Output, x.output...)
	e.Listening = append(e.Listening, x.listening...)
	for _, p := range x.ports {
		e.PortsAccepting = append(e.PortsAccepting, nodeproto.PortResult{Port: p.Port, Accepting: p.Accepting, Error: p.Error, IPv4Accepting: p.IPv4})
	}
	if x.state == "running" {
		e.UpMs = (now - x.startBoot) / 1e6
		// A rise is reported only once the sandbox has outlived it by oomSettle: in the Sandbox
		// class a kill takes the sentry, and with it the whole instance, so a rise followed by
		// the exit is the instance's own end, not a child's.
		c := x.oomCount
		if now-x.oomBoot < int64(oomSettle) {
			c = x.oomPrev
		}
		if c -= x.oomBase; c > 0 {
			e.OOMKills, e.SinceOOMMs = c, max((now-x.oomBoot)/1e6, 1)
		}
		if x.readyBoot > 0 && now-x.probeBoot < int64(probeFresh) && now-x.startBoot >= int64(minUp) {
			e.Ready, e.ReadyForMs = true, (now-x.readyBoot)/1e6
			e.MaxReadyForMs = max(e.MaxReadyForMs, e.ReadyForMs)
		}
	}
	return e
}

// run is the execution's life on this agent: wait for the earlier generations, prepare, start
// the supervisor, then watch until the exit. A pending execution prepares first and waits for
// them in start (handover.go).
func (x *exe) run() {
	defer close(x.done)
	if len(x.after) > 0 {
		// Told to stop meanwhile, it still waits: its end is not reported while an earlier
		// generation runs, for the control plane counts that end as nothing running.
		for _, c := range x.after {
			<-c
		}
		x.ag.mu.Lock()
		stop := x.stopOn
		x.ag.mu.Unlock()
		if stop {
			x.set(func() { x.state, x.ended = "stopped", true })
			return
		}
	}
	if x.r == nil { // not adopted
		if !x.start() {
			return
		}
	}
	x.watch()
}

// start runs steps 1 to 5 of "Running an execution". It returns false when the execution
// ended before it started.
func (x *exe) start() bool {
	ag := x.ag
	if r, _ := state.ReadRecord(x.dir); r != nil {
		// An execution starts at most once.
		x.set(func() { x.state, x.ended = "failed", true; x.startErr = "execution " + x.id + " was started before" })
		return false
	}
	a := x.a
	ag.mu.Lock()
	pfx, node, pool := ag.prefix, ag.node, ag.o.IPv4Pool
	ag.mu.Unlock()
	addr, err := netip.ParseAddr(a.Address)
	if err != nil {
		addr = netns.Addr(pfx, 1, a.Instance.String())
	}
	ns, veth := netns.Names(x.id)
	// The record is a file on the node's disk, so it holds the assignment without any
	// secret's value: the names, versions and paths stay, for adoption. A declared file's
	// content is left out of it too; each file's path, size and digest are kept beside it.
	raw, _ := json.Marshal(withoutSecretValues(a))
	r := &state.Record{ID: x.id, Instance: a.Instance.String(), Generation: uint64(a.Generation), Phase: state.Preparing,
		Image: a.Image, Args: a.Command, Env: envList(a.Env), Memory: a.Memory, Ports: portList(a.Ports),
		Address: addr.String(), NetNS: ns, Veth: veth, Cgroup: sandbox.CgroupPathIn(x.group, x.id),
		Bundle: filepath.Join(x.dir, "bundle"), Runsc: ag.rs.Path, RunscRoot: ag.rs.Root,
		RunscArgs: rootfsArgs(ag.o.RootfsWrites), CreatedBoot: state.BootNanos(), Assignment: raw,
		Files: fileNotes(a.Files)}
	fail := func(f func()) bool {
		x.cleanup(r)
		clearSecretValues(a)
		x.set(func() {
			f()
			x.state, x.ended = "failed", true
			x.output = lastLines(filepath.Join(x.dir, "log"), 5)
			x.a = withoutSecretValues(x.a)
		})
		ag.logf("failed %s: %s%s%s%s", x.id, x.pullErr, x.startErr, x.volErr, ifs(x.fileErr != "", "file "+x.filePath+": "+x.fileErr))
		return false
	}
	// A declared file the node cannot deliver: the execution fails before its process runs,
	// and the report names the file (R0114).
	fileFail := func(path, msg string) bool {
		if path == "" {
			path = "(all)" // a count or a total, not one file
		}
		os.WriteFile(filepath.Join(x.dir, "log"), []byte("file "+path+": "+msg+"\n"), 0o600)
		return fail(func() { x.filePath, x.fileErr = path, msg })
	}
	if err := ag.d.WriteRecord(r); err != nil {
		return fail(func() { x.startErr = err.Error() })
	}
	// A pending execution's record is not the instance's yet: the rules, the path, the volumes
	// and the gateway go on with the current execution's until this one takes over.
	if !x.pending {
		x.set(func() { x.r = r })
	}
	// prepare is everything that needs nothing an earlier generation holds: the checks of the
	// secrets and the files, the files' contents, the pull, the unpack and the check of the
	// image's user. A pending execution runs it while the current one still runs (handover.go).
	prepare := func() error {
		// The node checks each delivery itself, before anything of the instance is made: where a
		// file lands, a variable's name, the mode and the owner (nodeproto.CheckSecretDeliveries,
		// the rules plan applies). One bad delivery refuses the start; nothing is delivered in part.
		if err := nodeproto.CheckSecretDeliveries(a.Secrets); err != nil {
			msg := "the node refuses this instance's secrets: " + err.Error()
			os.WriteFile(filepath.Join(x.dir, "log"), []byte(msg+"\n"), 0o600)
			return &prepFailure{set: func() { x.startErr = msg }}
		}
		// A secret the control plane could not read: the instance does not start without it.
		for _, d := range a.Secrets {
			if d.Error != "" {
				msg := fmt.Sprintf("secret %s version %d was not sent: %s", d.Secret, d.Version, d.Error)
				os.WriteFile(filepath.Join(x.dir, "log"), []byte(msg+"\n"), 0o600)
				return &prepFailure{set: func() { x.startErr = msg }}
			}
		}
		// The files, checked by the node itself as plan checked them (nodeproto.CheckFiles).
		if p, err := nodeproto.CheckFiles(a.Files, mountPaths(a.Volumes), secretPaths(a.Secrets)); err != nil {
			return &prepFailure{file: true, path: p, msg: "the node refuses this instance's files: " + err.Error()}
		}
		// Files sent by digest (protocol 15, files.go): each content from the node's copy, or
		// fetched and checked against its digest first. The execution is reported pulling
		// meanwhile. Told to stop while it waits, it ends stopped with nothing of its sandbox
		// made; its record stays, so it still starts at most once. The count and total are
		// checked again with the bytes in hand.
		files, stopped, ferr := ag.files.resolve(a, x.stopc)
		switch {
		case stopped:
			return &prepFailure{stopped: true}
		case ferr != nil:
			return &prepFailure{file: true, path: ferr.Path, msg: ferr.Err.Error()}
		}
		a.Files = files
		if p, err := nodeproto.CheckFiles(a.Files, mountPaths(a.Volumes), secretPaths(a.Secrets)); err != nil {
			return &prepFailure{file: true, path: p, msg: "the node refuses this instance's files: " + err.Error()}
		}
		dg, _, err := ag.cache.Pull(a.Image)
		if err != nil {
			msg := strings.TrimSpace(err.Error())
			// The cache holds another image than the one the reference declares: not a failed
			// pull but a refused start (R0109), with both digests in the node's words.
			var rf *image.Refused
			if errors.As(err, &rf) {
				os.WriteFile(filepath.Join(x.dir, "log"), []byte("image "+a.Image+": "+msg+"\n"), 0o600)
				return &prepFailure{set: func() { x.startErr = msg }}
			}
			os.WriteFile(filepath.Join(x.dir, "log"), []byte("pulling "+a.Image+"\npull failed: "+msg+"\n"), 0o600)
			return &prepFailure{set: func() { x.pullErr = msg }}
		}
		x.set(func() { x.digest = dg })
		r.Digest = dg
		holdAfterPull(a.Image, dg)
		// The image is unpacked before anything else of the instance is made, so its own user is
		// known first: no instance runs as uid 0 (ADR 0013). A refused execution gets no volume,
		// cgroup, address, namespace or sandbox; the node's words go to the instance's log and to
		// its start error (R0109). What is unpacked is the manifest the pull returned, dg, by
		// digest, with every blob hashed first (plans/home-cluster.md, "Build log: the unpack is
		// bound to the pulled digest").
		if err := ag.cache.UnpackDigest(a.Image, dg, r.Bundle); err != nil {
			os.WriteFile(filepath.Join(x.dir, "log"), []byte("image "+a.Image+": "+err.Error()+"\n"), 0o600)
			return &prepFailure{set: func() { x.startErr = err.Error() }}
		}
		if err := sandbox.CheckNotRoot(r.Bundle, a.User, sandbox.ImageUser(ag.cache.Dir, dg)); err != nil {
			os.WriteFile(filepath.Join(x.dir, "log"), []byte(err.Error()+"\n"), 0o600)
			return &prepFailure{set: func() { x.startErr = err.Error() }}
		}
		return nil
	}
	// stoppedBefore ends an execution told to stop before its supervisor was started: it starts
	// nothing, and what this start made is undone (cleanup: the namespace, the cgroup, the bundle,
	// the secrets and the files; a volume stays as it is, with its data).
	stoppedBefore := func(why string) bool {
		x.cleanup(r)
		clearSecretValues(a)
		x.set(func() { x.state, x.ended = "stopped", true; x.a = withoutSecretValues(x.a) })
		ag.logf("stopped %s %s", x.id, why)
		return false
	}
	// The order (decision 9): an execution made while the current one runs prepares first, then
	// takes over and waits for the earlier generations to end; a failure is reported after that.
	var perr error
	late := false
	if x.pending {
		var stopped bool
		stopped, perr = prepareThenReplace(prepare, x.handOver)
		// Told to stop while it waited for the generations it replaces to end (a newer one
		// arrived, or the set left the instance out): it starts nothing, as an execution told
		// to stop while it waits in run (plans/one-application.md, "Build log: U on a machine").
		ag.mu.Lock()
		late = !stopped && x.stopOn
		ag.mu.Unlock()
		if stopped || late {
			perr = &prepFailure{stopped: true}
		}
	} else {
		perr = prepare()
	}
	if perr != nil {
		pf, ok := perr.(*prepFailure)
		switch {
		case !ok:
			return fail(func() { x.startErr = perr.Error() })
		case pf.stopped:
			why := "while its declared files were fetched"
			switch {
			case late:
				why = "after the generation it replaces ended, before it started"
			case x.pending:
				why = "before it took over from the generation it replaces"
			}
			return stoppedBefore(why)
		case pf.file:
			return fileFail(pf.path, pf.msg)
		default:
			return fail(pf.set)
		}
	}
	// The stop is read again, under the lock, at each point after which the execution would
	// touch the node: here, before its volumes are made, and below, before its supervisor is
	// started. A newer generation or a hold that reaches the agent after the read above, while
	// this one makes its volumes and its namespace (about 0.4 s on a test machine), would
	// otherwise not prevent its start: a replaced or held generation would run on the volume
	// until its stop ended (plans/one-application.md, "Build log: U, the check and its fix").
	// The same in run's path: it reads the stop only before start, and nothing read it again
	// after a preparation that was not pending.
	if x.toldToStop() {
		if x.pending {
			return stoppedBefore("after the generation it replaces ended, before it started")
		}
		return stoppedBefore("after it was prepared, before it started")
	}
	if x.pending {
		x.set(func() { x.r = r })
	}
	// Volumes are made and mounted on the node before anything else of the sandbox exists.
	var binds []sandbox.Bind
	for _, v := range a.Volumes {
		src, err := ag.vols.ready(v.Volume)
		if err != nil {
			msg := err.Error()
			os.WriteFile(filepath.Join(x.dir, "log"), []byte("volume "+v.Volume.String()+": "+msg+"\n"), 0o600)
			return fail(func() { x.volMissing, x.volErr = v.Volume, msg })
		}
		binds = append(binds, sandbox.Bind{Source: src, Dest: v.Path})
	}
	step := func() error {
		if err := sandbox.EnsureParent(); err != nil {
			return err
		}
		if err := sandbox.CreateCgroupIn(x.group, r.ID, r.Memory); err != nil {
			return err
		}
		if x.group != "" {
			ag.cpuCheck()
		}
		v4, err := ag.d.AllocIPv4(pool, r.Instance)
		if err != nil {
			return err
		}
		r.IPv4 = v4.String()
		if err := ag.d.WriteRecord(r); err != nil {
			return err
		}
		if err := netns.Setup(netns.Config{NS: ns, Veth: veth, Prefix: pfx, Node: node, Addr: addr,
			IPv4: v4, Gateway4: pool.Masked().Addr().Next()}); err != nil {
			return err
		}
		// The rules know the new veth before its sandbox can send.
		if err := ag.rulesNow(); err != nil {
			return err
		}
		host := hostName(a)
		o := sandbox.SpecOptions{Args: a.Command, Env: r.Env, Hostname: host, Resolver: pool.Masked().Addr().Next().String(),
			NetNS: netns.Path(ns), Cgroup: r.Cgroup, Memory: r.Memory, Hosts: hosts(addr, host, a.Calls),
			HostsFile: filepath.Join(x.dir, "hosts"), Binds: binds, User: a.User}
		// Secrets: files in the agent's ramfs, bound read-only; values for the environment
		// go into a config.json in the ramfs. Nothing of them is written under x.dir.
		if len(a.Secrets) > 0 {
			files, env := secretDeliveries(a.Secrets)
			if err := sandbox.EnsureSecretsMount(); err != nil {
				return err
			}
			uid, gid, err := sandbox.SpecUserAs(r.Bundle, a.User)
			if err != nil {
				return err
			}
			if o.ReadOnly, err = sandbox.WriteSecrets(r.ID, uid, gid, files); err != nil {
				return err
			}
			if len(env) > 0 {
				o.SecretEnv, o.SpecDir = env, filepath.Join(sandbox.SecretsDir(r.ID), "spec")
				r.Spec = o.SpecDir
			}
		}
		// Declared files: written into the execution's own directory, which only root can
		// reach, each with its mount point made beneath the image's root with no symlink
		// followed, and bound read-only (sandbox.WriteFiles).
		if len(a.Files) > 0 {
			uid, gid, err := sandbox.SpecUserAs(r.Bundle, a.User)
			if err != nil {
				return err
			}
			fb, err := sandbox.WriteFiles(filepath.Join(x.dir, "files"), r.Bundle, uid, gid, a.Files)
			if err != nil {
				return err
			}
			o.ReadOnly = append(o.ReadOnly, fb...)
		}
		return sandbox.PatchSpec(r.Bundle, o)
	}
	if err := step(); err != nil {
		var fe *sandbox.FileError
		if errors.As(err, &fe) {
			return fileFail(fe.Path, fe.Err.Error())
		}
		return fail(func() { x.startErr = err.Error() })
	}
	// The record says started before the supervisor exists, so an agent killed in between
	// never starts this execution again: adoption finds the supervisor by its command line,
	// or, with none, counts the execution as dropped.
	r.Phase, r.StartedBoot = state.Started, state.BootNanos()
	if err := ag.d.WriteRecord(r); err != nil {
		return fail(func() { x.startErr = err.Error() })
	}
	// The second read, as late as it can be without holding the lock across the start: a stop
	// that lands after it is the supervisor's fork and exec away from being seen, and is handled
	// by watch, as the stop of a running execution.
	ag.mu.Lock()
	ag.finished[x.id] = true
	stop := x.stopOn
	ag.mu.Unlock()
	if stop {
		return stoppedBefore("after its volumes and namespace were made, before it started")
	}
	pid, start, err := sandbox.StartSupervisor(x.dir, false)
	if err != nil {
		return fail(func() { x.startErr = err.Error() })
	}
	r.SupervisorPID, r.SupervisorStart = pid, start
	ag.d.WriteRecord(r)
	ag.mu.Lock()
	ag.finished[x.id] = true
	ag.mu.Unlock()
	// The sandbox has what it needs: the agent clears and drops its own copy of each value.
	clearSecretValues(a)
	x.set(func() { x.state, x.startBoot = "running", r.StartedBoot; x.a = withoutSecretValues(x.a) })
	ag.mu.Lock()
	x.rewriteHosts() // calls that changed while the execution was prepared
	ag.mu.Unlock()
	ag.logf("started %s", x.id)
	return true
}

// prepFailure is how an execution's preparation ended early: told to stop, a declared file the
// node cannot deliver (R0114), or what the report says otherwise (set).
type prepFailure struct {
	stopped   bool
	file      bool
	path, msg string
	set       func()
}

func (p *prepFailure) Error() string { return "the execution was not prepared: " + p.msg }

// handOver is a pending execution's step once it has prepared (handover.go). Unless it was told
// to stop, it becomes the instance's current execution and asks the one it replaces to stop.
// When it is the current execution, it gives the done channel of every earlier generation of
// the instance still running, which the caller waits for before anything is made or reported.
// A pending execution told to stop while the current one ran on takes over nothing and waits
// for nothing: it was never reported, and it made nothing the current one holds. prepErr is its
// preparation's error, for the log's line only: the agent's log says that the image was pulled
// and unpacked before the instance it replaces was asked to stop (scripts/one-application.sh,
// U.3 and U.4).
func (x *exe) handOver(prepErr error) (earlier []<-chan struct{}, stopped bool) {
	ag := x.ag
	ag.mu.Lock()
	defer ag.mu.Unlock()
	inst := x.a.Instance
	stopped = x.stopOn || ag.next[inst] != x
	if !stopped {
		delete(ag.next, inst)
		if cur := ag.execs[inst]; cur != nil && cur != x {
			if prepErr == nil {
				ag.logf("prepared %s, its image pulled and unpacked, while %s ran: stopping %s", x.id, cur.id, cur.id)
			} else {
				ag.logf("not prepared %s while %s ran: stopping %s; the reason is reported once it has ended", x.id, cur.id, cur.id)
			}
			cur.requestStop()
			ag.old = append(ag.old, cur)
		}
		ag.execs[inst] = x
	}
	if ag.execs[inst] == x {
		for _, o := range ag.old {
			if o != x && o.a.Instance == inst && o.a.Generation < x.a.Generation && !o.gone() {
				earlier = append(earlier, o.done)
			}
		}
	}
	return earlier, stopped
}

// cpuCheck logs, once for the process, that tenants do not share the node's CPU equally when
// an execution was put in a tenant's group and the cpu controller is not on for the groups
// (sandbox.CPUShared). The execution runs all the same: nothing is declared, so nothing is
// refused (plans/two-tenants.md, decision 13).
func (ag *Agent) cpuCheck() {
	if ok, why := sandbox.CPUShared(); !ok && ag.cpuWarned.CompareAndSwap(false, true) {
		ag.logf("tenants do not share this node's CPU equally: %s", why)
	}
}

// watch polls memory every 200 ms, probes every 1 s, reads listening ports while not ready,
// checks the supervisor every 1 s, and handles a stop request, until the exit.
func (x *exe) watch() {
	ag := x.ag
	var lastProbe, lastListen, lastCheck, lastSave time.Time
	stopping := false
	var stopAt time.Time
	grace := time.Duration(x.a.StopGraceMs) * time.Millisecond
	if grace <= 0 {
		grace = 10 * time.Second
	}
	killed := false
	tick := time.NewTicker(pollEvery)
	defer tick.Stop()
	for {
		if e, _ := state.ReadExit(x.dir); e != nil {
			x.poll()
			x.end(e, stopping, true)
			return
		}
		x.poll()
		now := time.Now()
		if !stopping && now.Sub(lastProbe) >= probe.Every {
			lastProbe = now
			x.probe()
		}
		ag.mu.Lock()
		ready := x.readyBoot > 0
		ag.mu.Unlock()
		if !stopping && !ready && now.Sub(lastListen) >= listenEvery && state.BootNanos()-x.startBoot >= int64(minUp) {
			lastListen = now
			if out, err := ag.rs.Exec(x.id, 3*time.Second, "cat", "/proc/net/tcp", "/proc/net/tcp6"); err == nil || out != "" {
				l := probe.Listening(out)
				x.set(func() { x.listening = l })
			}
		}
		if now.Sub(lastCheck) >= checkEvery {
			lastCheck = now
			if x.checkSupervisor() {
				continue
			}
		}
		if now.Sub(lastSave) >= 5*time.Second {
			lastSave = now
			x.save()
		}
		select {
		case <-x.stopc:
			if !stopping {
				stopping, stopAt = true, now
				ag.rs.Kill(x.id, "TERM")
			}
		default:
		}
		if stopping && !killed && time.Since(stopAt) >= grace {
			killed = true
			ag.rs.Kill(x.id, "KILL")
		}
		if stopping && time.Since(stopAt) >= grace+5*time.Second {
			// No exit five seconds after KILL: delete the container; the supervisor then ends.
			ag.rs.Delete(x.id)
		}
		<-tick.C
	}
}

// checkSupervisor handles a supervisor that died before writing the exit. It returns true when
// the exit was written here.
func (x *exe) checkSupervisor() bool {
	r := x.r
	if sandbox.SupervisorAlive(r) {
		return false
	}
	if e, _ := state.ReadExit(x.dir); e != nil {
		return false
	}
	if x.ag.rs.State(x.id) == "running" {
		pid, start, err := sandbox.StartSupervisor(x.dir, true)
		if err == nil {
			r.SupervisorPID, r.SupervisorStart = pid, start
			x.ag.d.WriteRecord(r)
			x.ag.logf("supervisor of %s lost: supervise --wait %d", x.id, pid)
			return false
		}
	}
	m := sandbox.ReadMem(x.id)
	e := &state.Exit{Code: -1, OOMKill: m.OOMKill, Peak: m.Peak, EndBoot: state.BootNanos(), EndWall: time.Now(),
		LostStatus: true, Error: "the supervisor died and the container is gone"}
	state.WriteExit(x.dir, e)
	return true
}

// poll reads the cgroup's memory.events and peak.
func (x *exe) poll() {
	m := sandbox.ReadMem(x.id)
	if !m.OK {
		return
	}
	now := state.BootNanos()
	x.set(func() {
		if len(x.samples) == 0 && !x.adopted {
			x.oomBase = m.OOMKill
		}
		if m.OOMKill > x.oomCount {
			x.oomPrev, x.oomBoot = x.oomCount, now
		}
		x.oomCount, x.peak = m.OOMKill, m.Peak
		if m.Max > 0 {
			x.limit = m.Max
		}
		x.samples = append(x.samples, oomSample{now, m.OOMKill})
		if len(x.samples) > 64 {
			x.samples = x.samples[len(x.samples)-32:]
		}
	})
}

// probe checks every declared port once.
func (x *exe) probe() {
	v6, _ := netip.ParseAddr(x.r.Address)
	v4, _ := netip.ParseAddr(x.r.IPv4)
	res := probe.Ports(v6, v4, x.r.Ports)
	now := state.BootNanos()
	ok := probe.All(res)
	became := false
	x.set(func() {
		x.ports, x.probeBoot = res, now
		up := now-x.startBoot >= int64(minUp)
		switch {
		case ok && up && x.readyBoot == 0:
			x.readyBoot, x.everReady, became = now, true, true
		case !ok:
			if x.readyBoot > 0 {
				x.maxReadyMs = max(x.maxReadyMs, (now-x.readyBoot)/1e6)
			}
			x.readyBoot = 0
		}
		if x.readyBoot > 0 {
			x.maxReadyMs = max(x.maxReadyMs, (now-x.readyBoot)/1e6)
		}
	})
	if became {
		x.save()
	}
}

// save writes ever_ready and max_ready_for_ms to the record, so a restart keeps them.
func (x *exe) save() {
	x.ag.mu.Lock()
	x.r.EverReady, x.r.MaxReadyMs = x.everReady, x.maxReadyMs
	x.ag.mu.Unlock()
	x.ag.d.WriteRecord(x.r)
}

// end turns the supervisor's exit into the report's. With clean, it also cleans up; adoption
// leaves that until the welcome.
func (x *exe) end(e *state.Exit, stopped, clean bool) {
	ag := x.ag
	ag.mu.Lock()
	var base int64 = x.oomBase
	for _, s := range x.samples {
		if s.boot <= e.EndBoot-int64(2*pollEvery) {
			base = s.count
		}
	}
	ag.mu.Unlock()
	if x.adopted && len(x.samples) == 0 {
		base = 0
	}
	ex := &nodeproto.Exit{Code: e.Code, Signal: e.Signal, LostStatus: e.LostStatus, Process: process(x.a),
		OOMKilled: e.Signal == 9 && e.OOMKill > base}
	if x.startBoot > 0 && e.EndBoot > x.startBoot {
		ex.RanMs = (e.EndBoot - x.startBoot) / 1e6
	}
	out := lastLines(filepath.Join(x.dir, "log"), 5)
	if clean {
		x.cleanup(x.r)
	} else {
		x.unclean = true
	}
	x.set(func() {
		x.output, x.endBoot, x.readyBoot, x.ports, x.listening, x.ended = out, e.EndBoot, 0, nil, nil, true
		if e.Peak > 0 {
			x.peak = e.Peak
		}
		x.oomCount = e.OOMKill
		switch {
		case e.StartError != "":
			x.state, x.startErr = "failed", e.StartError
		case stopped:
			x.state = "stopped"
		default:
			x.state, x.exit = "exited", ex
		}
	})
	ag.rulesLater()
	if stopped {
		ag.logf("stopped %s", x.id)
	} else {
		tail := ""
		if ex.OOMKilled {
			tail = " oom_killed"
		}
		if ex.LostStatus {
			tail += " lost_status"
		}
		ag.logf("exited %s: code %d signal %d%s%s", x.id, ex.Code, ex.Signal, tail, ifs(e.StartError != "", " start_error "+e.StartError))
	}
}

func ifs(c bool, s string) string {
	if c {
		return s
	}
	return ""
}

// cleanup removes the container, the namespace, the cgroup and the bundle, caps the log and
// marks the record ended. The record, exit.json and log stay.
func (x *exe) cleanup(r *state.Record) {
	cleanup(x.ag.d, x.ag.rs, r)
}

func cleanup(d *state.Dir, rs sandbox.Runsc, r *state.Record) {
	if r == nil {
		return
	}
	rs.Delete(r.ID)
	if r.NetNS != "" {
		netns.Teardown(r.NetNS, r.Veth)
	}
	for i := 0; i < 50; i++ {
		if err := sandbox.RemoveCgroup(r.ID); err == nil || os.IsNotExist(err) {
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	if r.Bundle != "" {
		os.RemoveAll(r.Bundle)
	}
	sandbox.RemoveSecrets(r.ID) // every value the node held for the execution
	// The declared files' copies (plans/home-cluster.md, 1.2): the record keeps each one's
	// path, size and digest, and no content stays on the node once the execution ended.
	sandbox.RemoveFiles(filepath.Join(d.ExecDir(r.ID), "files"))
	// The log is cut to its last MiB, and log.1 goes: an ended execution's output stays
	// readable through the API under that cap, at the same positions (outlog;
	// plans/home-cluster.md, 1.1).
	outlog.Cut(d.ExecDir(r.ID), endedLog)
	r.Phase = state.Ended
	d.WriteRecord(r)
	pruneEnded(d, r.Instance, keepEnded)
}

// endedLog is how much of an ended execution's output its log keeps.
const endedLog = 1 << 20

// keepEnded is how many ended executions of one instance keep their directory (record,
// exit.json and capped log). The newest of them is the last ended generation, whose output
// `nextgen logs` reads after the next start (plans/home-cluster.md, 1.1). Without a limit each restart or change left one more, for good:
// 200 changes of one workload left 200 directories (plans/home-trial.md, "Build log: shown
// after level 2").
const keepEnded = 3

// pruneEnded removes the directories of an instance's ended executions past the newest keep.
// An execution's ID is the instance, then the generation padded to ten digits, so the names
// sort by generation. Only a directory whose record says ended is removed.
func pruneEnded(d *state.Dir, instance string, keep int) {
	if instance == "" {
		return
	}
	names, _ := filepath.Glob(d.ExecDir(instance + "-*"))
	sort.Strings(names)
	ended := 0
	for i := len(names) - 1; i >= 0; i-- {
		r, err := state.ReadRecord(names[i])
		if err != nil || r.Phase != state.Ended || r.Instance != instance {
			continue
		}
		ended++
		if ended > keep {
			os.RemoveAll(names[i])
		}
	}
}

// stopDirect stops an adopted execution without its goroutine: used only when the process is
// told to stop everything before it ever ran one.
func (x *exe) stopDirect() {
	if x.r == nil || x.ended {
		return
	}
	rs := x.ag.rs
	if e, _ := state.ReadExit(x.dir); e == nil {
		rs.Kill(x.id, "TERM")
		grace := time.Duration(x.a.StopGraceMs) * time.Millisecond
		if grace <= 0 {
			grace = 10 * time.Second
		}
		if !waitExit(x.dir, grace) {
			rs.Kill(x.id, "KILL")
			waitExit(x.dir, 3*time.Second)
		}
	}
	x.cleanup(x.r)
	x.ag.logf("stopped %s", x.id)
}

func waitExit(dir string, d time.Duration) bool {
	for end := time.Now().Add(d); time.Now().Before(end); time.Sleep(50 * time.Millisecond) {
		if e, _ := state.ReadExit(dir); e != nil {
			return true
		}
	}
	return false
}

func process(a nodeproto.Assignment) string {
	if len(a.Command) > 0 && a.Command[0] != "" {
		return path.Base(a.Command[0])
	}
	return a.WorkloadName
}

func envList(m map[string]string) []string {
	out := make([]string, 0, len(m))
	for k, v := range m {
		out = append(out, k+"="+v)
	}
	sort.Strings(out)
	return out
}

func portList(ps []nodeproto.Port) []int {
	out := []int{}
	for _, p := range ps {
		if p.Protocol == "" || strings.EqualFold(p.Protocol, "tcp") {
			out = append(out, p.Port)
		}
	}
	return out
}

// hosts is /etc/hosts: the instance itself and every callee, by workload name.
func hosts(self netip.Addr, name string, calls []nodeproto.Call) string {
	var b strings.Builder
	fmt.Fprintf(&b, "127.0.0.1\tlocalhost\n::1\tlocalhost\n%s\t%s\n", self, name)
	for _, c := range calls {
		if a, err := netip.ParseAddr(c.Address); err == nil && c.Workload != "" {
			fmt.Fprintf(&b, "%s\t%s\n", a, c.Workload)
		}
	}
	return b.String()
}

func lastLines(p string, n int) []string {
	f, err := os.Open(p)
	if err != nil {
		return []string{}
	}
	defer f.Close()
	st, _ := f.Stat()
	off := int64(0)
	if st != nil && st.Size() > 16<<10 {
		off = st.Size() - 16<<10
	}
	b := make([]byte, 16<<10)
	k, _ := f.ReadAt(b, off)
	ls := strings.Split(strings.TrimRight(string(b[:k]), "\n"), "\n")
	if off > 0 && len(ls) > 0 {
		ls = ls[1:]
	}
	if len(ls) == 1 && ls[0] == "" {
		ls = []string{}
	}
	if len(ls) < n && !strings.HasSuffix(p, ".1") {
		// The supervisor has just moved the log to log.1: the last lines are there.
		ls = append(lastLines(p+".1", n-len(ls)), ls...)
	}
	if len(ls) > n {
		ls = ls[len(ls)-n:]
	}
	return ls
}

func hostName(a nodeproto.Assignment) string {
	if a.WorkloadName != "" {
		return a.WorkloadName
	}
	return strings.ReplaceAll(a.Name, "/", "-")
}

// rewriteHosts writes the live calls into the running sandbox's /etc/hosts; the caller holds
// the mutex.
func (x *exe) rewriteHosts() {
	if x.r == nil || x.ended {
		return
	}
	go x.writeHosts()
}

// writeHosts writes the hosts file from the live calls as they are when it holds the
// execution's hosts lock. Writers run one at a time and each reads the state afresh, so the
// last write carries the last change, whatever order the goroutines run in.
func (x *exe) writeHosts() {
	x.hostsMu.Lock()
	defer x.hostsMu.Unlock()
	x.ag.mu.Lock()
	if x.r == nil || x.ended {
		x.ag.mu.Unlock()
		return
	}
	addr, _ := netip.ParseAddr(x.r.Address)
	text := hosts(addr, hostName(x.a), append([]nodeproto.Call(nil), x.a.Calls...))
	x.ag.mu.Unlock()
	sandbox.WriteHosts(filepath.Join(x.dir, "hosts"), text)
}

// rootfsArgs limits what an instance writes to its root filesystem. runsc keeps those writes
// in a file beside the bundle (the default medium, self); size caps that file, and a write
// past it fails inside the instance with ENOSPC. 0 leaves runsc's default.
func rootfsArgs(limit int64) []string {
	if limit <= 0 {
		return nil
	}
	return []string{fmt.Sprintf("--overlay2=root:self,size=%d", limit)}
}

// clearSecretValues zeroes the bytes of every secret value an assignment holds.
func clearSecretValues(a nodeproto.Assignment) {
	for _, d := range a.Secrets {
		for _, v := range d.Values {
			clear(v.Value)
		}
	}
}

// withoutSecretValues is an assignment with every secret's value dropped: what
// may be written to the node's disk, or kept once the sandbox has started.
func withoutSecretValues(a nodeproto.Assignment) nodeproto.Assignment {
	ds := make([]nodeproto.SecretDelivery, len(a.Secrets))
	for i, d := range a.Secrets {
		vs := make([]nodeproto.SecretValue, len(d.Values))
		for j, v := range d.Values {
			vs[j] = nodeproto.SecretValue{Field: v.Field}
		}
		d.Values = vs
		ds[i] = d
	}
	a.Secrets = ds
	// A declared file's content is in the execution's own files directory while it runs, and
	// nowhere else on the node: not in the record, and not kept in memory once it started.
	fs := make([]nodeproto.File, len(a.Files))
	for i, f := range a.Files {
		f.Content = nil
		fs[i] = f
	}
	a.Files = fs
	return a
}

// fileNotes is what the record keeps of each declared file: its path, size and SHA-256, as the
// digest gives them for a file sent by digest.
func fileNotes(fs []nodeproto.File) []state.FileNote {
	var out []state.FileNote
	for _, f := range fs {
		if f.Digest != nil {
			out = append(out, state.FileNote{Path: f.Path, Bytes: int(f.Digest.Size), SHA256: f.Digest.SHA256})
			continue
		}
		s := sha256.Sum256(f.Content)
		out = append(out, state.FileNote{Path: f.Path, Bytes: len(f.Content), SHA256: hex.EncodeToString(s[:])})
	}
	return out
}

// mountPaths are the paths of the volumes an instance attaches; secretPaths those of its
// secret files and directories. A declared file meets neither (nodeproto.CheckFiles).
func mountPaths(vs []nodeproto.Attach) []string {
	var out []string
	for _, v := range vs {
		out = append(out, v.Path)
	}
	return out
}

func secretPaths(ds []nodeproto.SecretDelivery) []string {
	var out []string
	for _, d := range ds {
		if d.Deliver == "file" {
			out = append(out, d.Path)
		}
	}
	return out
}

// secretDeliveries turns an assignment's secrets into the files to write and the
// environment's KEY=VALUE pairs.
func secretDeliveries(ds []nodeproto.SecretDelivery) (files []sandbox.SecretFile, env []string) {
	for _, d := range ds {
		if d.Deliver == "environment" {
			for _, v := range d.Values {
				name := v.Field
				if d.Field != "" && d.Variable != "" {
					name = d.Variable
				}
				env = append(env, name+"="+string(v.Value))
			}
			continue
		}
		f := sandbox.SecretFile{Dest: d.Path, Dir: d.Field == "", Mode: os.FileMode(d.Mode) & 0o444, User: d.User}
		for _, v := range d.Values {
			f.Fields = append(f.Fields, sandbox.SecretField{Name: v.Field, Value: v.Value})
		}
		files = append(files, f)
	}
	return files, env
}

// holdAfterPull is a test hook for scripts/unpack-digest.sh: with NEXTGEN_TEST_HOOKS=1 and
// NEXTGEN_TEST_HOLD_UNPACK=FILE, a start of the image FILE names waits between its pull and
// its unpack while FILE exists, at most 120 s, after writing the digest the pull returned to
// FILE.pulled. The script changes the cache in that gap. It is off unless both are set.
func holdAfterPull(ref, digest string) {
	f := os.Getenv("NEXTGEN_TEST_HOLD_UNPACK")
	if os.Getenv("NEXTGEN_TEST_HOOKS") != "1" || f == "" {
		return
	}
	b, err := os.ReadFile(f)
	if err != nil || strings.TrimSpace(string(b)) != ref {
		return
	}
	os.WriteFile(f+".pulled", []byte(digest+"\n"), 0o600)
	for end := time.Now().Add(120 * time.Second); time.Now().Before(end); time.Sleep(100 * time.Millisecond) {
		if _, err := os.Stat(f); os.IsNotExist(err) {
			return
		}
	}
}
