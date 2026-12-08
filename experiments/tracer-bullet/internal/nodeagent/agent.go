// Package nodeagent is the tracer bullet's node agent: it registers with the
// control plane, long-polls its complete desired set, runs each instance under
// gVisor through internal/runtime, and reports observations. PROTOCOL.md is the
// contract. Standard library only. Throwaway spike code.
package nodeagent

import (
	"bytes"
	"crypto/rand"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	goruntime "runtime"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"

	rt "tracerbullet/internal/runtime"
)

const agentVersion = "tb-0.3"

// ---- wire structs (PROTOCOL.md) ----

type registerReq struct {
	NodeName     string      `json:"node_name"`
	SessionID    string      `json:"session_id"`
	AgentVersion string      `json:"agent_version"`
	Runtime      runtimeInfo `json:"runtime"`
}

type runtimeInfo struct {
	Isolation    []string `json:"isolation"`
	RunscVersion string   `json:"runsc_version"`
	Arch         string   `json:"arch"`
	Network      *netInfo `json:"network,omitempty"`
}

// netInfo (PROTOCOL.md 4.1). cidr is the node-local IPv4 network the control
// plane assigns `address` from. cidr6 is B's addition: the /64 of the
// cluster's ULA /48 that instance IPv6 addresses (`address6`) come from.
type netInfo struct {
	CIDR    string `json:"cidr"`
	Gateway string `json:"gateway"`
	CIDR6   string `json:"cidr6,omitempty"`
}

type registerResp struct {
	NodeID      string `json:"node_id"`
	SessionID   string `json:"session_id"`
	PollWaitMS  int    `json:"poll_wait_ms"`
	HeartbeatMS int    `json:"heartbeat_ms"`
}

type workloadRef struct {
	ID       string `json:"id"`
	Tenant   string `json:"tenant"`
	Name     string `json:"name"`
	Revision int64  `json:"revision"`
}

type assignment struct {
	InstanceID          string      `json:"instance_id"`
	PlacementGeneration int64       `json:"placement_generation"`
	Workload            workloadRef `json:"workload"`
	Image               string      `json:"image"`
	Command             []string    `json:"command"`
	Port                int         `json:"port,omitempty"`
	Desired             string      `json:"desired"`
	// round 3 (PROTOCOL.md 4.2)
	Ports       []int             `json:"ports,omitempty"`
	Readiness   *readinessSpec    `json:"readiness,omitempty"`
	MemoryBytes int64             `json:"memory_bytes,omitempty"`
	Address     string            `json:"address,omitempty"`
	Peers       []peer            `json:"peers,omitempty"`
	Env         map[string]string `json:"env,omitempty"`
	Lifecycle   string            `json:"lifecycle,omitempty"`
}

type readinessSpec struct {
	Type      string `json:"type"`
	Ports     []int  `json:"ports"`
	PeriodMS  int    `json:"period_ms"`
	TimeoutMS int    `json:"timeout_ms"`
}

type peer struct {
	Name     string `json:"name"`
	Address  string `json:"address,omitempty"`
	Address6 string `json:"address6,omitempty"`
	Ports    []int  `json:"ports,omitempty"`
}

type assignmentsResp struct {
	Version   int64        `json:"version"`
	Instances []assignment `json:"instances"`
}

type observation struct {
	InstanceID          string   `json:"instance_id"`
	PlacementGeneration int64    `json:"placement_generation"`
	Revision            int64    `json:"revision"`
	ContainerID         string   `json:"container_id"`
	State               string   `json:"state"`
	StartedAt           string   `json:"started_at,omitempty"`
	FinishedAt          string   `json:"finished_at,omitempty"`
	ExitCode            *int     `json:"exit_code,omitempty"`
	Error               string   `json:"error,omitempty"`
	LastOutput          []string `json:"last_output"`
	// round 3 (PROTOCOL.md 4.3)
	Address   string        `json:"address,omitempty"`
	Address6  string        `json:"address6,omitempty"`
	Ready     *bool         `json:"ready,omitempty"`
	Readiness *readinessObs `json:"readiness,omitempty"`
	Processes []string      `json:"processes,omitempty"`
	Memory    *memObs       `json:"memory,omitempty"`
	OOM       *oomObs       `json:"oom,omitempty"`
	Evidence  *evidence     `json:"evidence,omitempty"`
}

type portResult struct {
	Port      int    `json:"port"`
	Accepting bool   `json:"accepting"`
	Error     string `json:"error,omitempty"`
	IPv4      string `json:"ipv4,omitempty"` // B: result at the IPv4 address, "accepting" or the error
}

type readinessObs struct {
	Ready       bool         `json:"ready"`
	Reason      string       `json:"reason"`
	Since       string       `json:"since,omitempty"`
	LastProbeAt string       `json:"last_probe_at,omitempty"`
	Probes      int          `json:"probes"`
	Ports       []portResult `json:"ports,omitempty"`
	Listening   []int        `json:"listening,omitempty"`
	ListenErr   string       `json:"listening_error,omitempty"`
	Type        string       `json:"type"`
	PeriodMS    int          `json:"period_ms"`
}

type memObs struct {
	LimitBytes   int64  `json:"limit_bytes"`
	PeakBytes    int64  `json:"peak_bytes"`
	CurrentBytes int64  `json:"current_bytes"`
	LimitHits    int64  `json:"limit_hits"` // memory.events max
	SampledAt    string `json:"sampled_at,omitempty"`
}

type oomObs struct {
	Killed  bool   `json:"killed"`
	Count   int64  `json:"count"`
	Process string `json:"process,omitempty"`
	PID     int    `json:"pid,omitempty"`
	At      string `json:"at,omitempty"`
	Source  string `json:"source"`
}

// evidence says what the agent checked about this container, and when,
// so a reader never mistakes a remembered state for an observed one.
type evidence struct {
	CheckedAt string `json:"checked_at"`
	Check     string `json:"check"`
	// last time runsc itself was asked (an exec), as opposed to the exit file
	RunscStateAt string `json:"runsc_state_at,omitempty"`
	RunscState   string `json:"runsc_state,omitempty"`
}

type reportReq struct {
	NodeID       string        `json:"node_id"`
	SessionID    string        `json:"session_id"`
	Seq          int64         `json:"seq"`
	SentAt       string        `json:"sent_at"`
	Observations []observation `json:"observations"`
	// B, round 3: when this agent process started; observations held before
	// that were re-checked at start (see each observation's evidence).
	AgentStartedAt string `json:"agent_started_at,omitempty"`
}

type reportResp struct {
	AckSeq int64 `json:"ack_seq"`
	Stale  []struct {
		InstanceID          string `json:"instance_id"`
		PlacementGeneration int64  `json:"placement_generation"`
		Reason              string `json:"reason"`
	} `json:"stale"`
}

// ---- agent state ----

// inst is one container the agent holds. Fields after mu are guarded by Agent.mu.
type inst struct {
	ID       string     `json:"container_id"`
	A        assignment `json:"assignment"`
	State    string     `json:"state"`
	Started  time.Time  `json:"started_at"`
	Finished time.Time  `json:"finished_at"`
	Exit     *int       `json:"exit_code"`
	Err      string     `json:"error"`
	Stopping bool       `json:"stopping"`
	Addr4    string     `json:"address,omitempty"`
	Addr6    string     `json:"address6,omitempty"`
	OOMCount int64      `json:"oom_count"`
	OOMAt    time.Time  `json:"oom_at"`
	Mem      rt.Mem     `json:"mem"`
	MemAt    time.Time  `json:"mem_at"`
	// not persisted
	gone     bool // removed from the machine; drop after the next report
	reported bool
	// readiness (not persisted: an adopted instance is probed again)
	portsOK     bool
	ready       bool
	readySince  time.Time
	lastProbe   time.Time
	probes      int
	portRes     []portResult
	reason      string
	listening   []int
	listenErr   string
	procs       []string
	diagAt      time.Time
	probing     bool
	checkedAt   time.Time
	check       string
	runscAt     time.Time
	runscState  string
	runningAt   time.Time
	readyLogged bool
}

type Agent struct {
	server, node string
	session      string
	nodeID       string
	regMu        sync.Mutex
	pollWait     time.Duration
	heartbeat    time.Duration
	client       *http.Client

	mu     sync.Mutex
	insts  map[string]*inst
	dirty  chan struct{}
	seq    int64
	tStart time.Time
	first  bool // first report logged
}

func newUUID() string {
	var b [16]byte
	rand.Read(b[:])
	b[6] = b[6]&0x0f | 0x40
	b[8] = b[8]&0x3f | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:])
}

func containerID(a assignment) string {
	return fmt.Sprintf("tb-%s-g%d", a.InstanceID, a.PlacementGeneration)
}

func ts(t time.Time) string {
	if t.IsZero() {
		return ""
	}
	return t.UTC().Format(time.RFC3339Nano)
}

// Main runs the agent until it gets stale_session (exit 3) or a fatal error.
func Main(args []string) error {
	if len(args) > 0 && args[0] == "agent" {
		args = args[1:]
	}
	host, _ := os.Hostname()
	fs := flag.NewFlagSet("agent", flag.ContinueOnError)
	server := fs.String("server", "http://host.orb.internal:7480", "control plane URL")
	node := fs.String("node", host, "node name")
	root := fs.String("root", rt.Root, "state directory")
	network := fs.String("network", "sandbox", "sandbox: own network namespace per instance (round 3); none: no network (round 1)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	rt.Root = *root
	rt.RunscFlags = []string{"--network=" + *network}
	netOn = *network == "sandbox"
	if err := rt.Init(); err != nil {
		return err
	}
	if netOn {
		t := time.Now()
		if err := rt.NodeNetSetup(); err != nil {
			return err
		}
		log.Printf("timing node_net_setup_ms=%d (forwarding, nft table tb_nat, cgroup /sys/fs/cgroup/tb)", time.Since(t).Milliseconds())
	} else if err := rt.CgroupParent(); err != nil {
		return err
	}
	log.SetFlags(log.LstdFlags | log.Lmicroseconds | log.LUTC)
	a := &Agent{
		server: strings.TrimRight(*server, "/"), node: *node, session: newUUID(),
		client: &http.Client{Timeout: 60 * time.Second},
		insts:  map[string]*inst{}, dirty: make(chan struct{}, 1), tStart: time.Now(),
		pollWait: 20 * time.Second, heartbeat: 5 * time.Second,
	}
	log.Printf("agent start node=%s session=%s server=%s runsc=%s network=%s", a.node, a.session, a.server, rt.RunscVersion(), *network)
	a.adopt()
	a.register()
	go a.reporter()
	a.markDirty()
	go a.watcher()
	return a.pollLoop()
}

var netOn bool

// adopt reloads what a previous session left on the machine, so a restart
// neither loses nor duplicates a running container.
func (a *Agent) adopt() {
	running := map[string]bool{}
	state := map[string]string{}
	now := time.Now()
	for _, id := range rt.List("tb-") {
		state[id] = rt.Status(id)
		running[id] = state[id] == "running"
	}
	for id, b := range rt.LoadMetas() {
		var in inst
		if json.Unmarshal(b, &in) != nil {
			continue
		}
		if code, done := rt.ExitCode(id); done {
			c := code
			in.Exit = &c
			if in.State != "exited" && in.State != "stopped" {
				if in.Stopping {
					in.State = "stopped"
				} else {
					in.State = "exited"
				}
				in.Finished = rt.ExitTime(id)
			}
		} else if running[id] {
			in.State = "running"
			in.runningAt = now
		} else if in.State == "pulling" {
			// Died before launch: forget it; reconcile pulls and starts it again.
			log.Printf("adopt %s: was pulling, starting over", id)
			rt.Remove(id)
			delete(running, id)
			continue
		} else if in.State == "starting" || in.State == "running" {
			// The agent died mid-start: no container and no exit status.
			in.State = "failed"
			in.Err = "agent restarted while the instance was " + in.State + "; container not found"
		}
		delete(running, id)
		in.checkedAt, in.runscAt, in.runscState = now, now, state[id]
		in.check = fmt.Sprintf("agent start: runsc state %q, exit file %s", state[id], map[bool]string{true: "present", false: "absent"}[in.Exit != nil])
		in.portsOK = false
		if m := rt.CgroupMem(id); m.OK {
			in.Mem, in.MemAt = m, now
			in.OOMCount = max(in.OOMCount, m.OOMKill)
		}
		a.insts[id] = &in
		log.Printf("adopt %s state=%s (%s)", id, in.State, in.check)
		if in.State == "running" {
			go a.prober(&in)
		}
	}
	for id := range running { // a tb- container with no record: we cannot report it, remove it
		log.Printf("adopt: removing unknown container %s", id)
		rt.Remove(id)
	}
}

func (a *Agent) post(path string, body, out any) (int, error) {
	b, _ := json.Marshal(body)
	resp, err := a.client.Post(a.server+path, "application/json", bytes.NewReader(b))
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	rb, _ := io.ReadAll(resp.Body)
	if resp.StatusCode == 409 && strings.Contains(string(rb), "stale_session") {
		a.staleExit()
	}
	if path != "/v1/node/register" && unknownNode(resp.StatusCode, rb) {
		a.reregister()
	}
	if resp.StatusCode != 200 {
		return resp.StatusCode, fmt.Errorf("%s: %d %s", path, resp.StatusCode, strings.TrimSpace(string(rb)))
	}
	if out != nil {
		if err := json.Unmarshal(rb, out); err != nil {
			return resp.StatusCode, err
		}
	}
	return 200, nil
}

// unknownNode is the control plane saying it does not know this node or
// session, as after its own restart (it keeps nodes in memory). The agent
// registers again with the same session ID; this is not a new session.
func unknownNode(status int, body []byte) bool {
	return (status == 404 || status == 409) &&
		(strings.Contains(string(body), "unknown_node") || strings.Contains(string(body), "unknown_session"))
}

func (a *Agent) reregister() {
	a.regMu.Lock()
	defer a.regMu.Unlock()
	log.Printf("control plane does not know node %s session %s: registering again", a.node, a.session)
	a.register()
}

func (a *Agent) getNodeID() string { a.regMu.Lock(); defer a.regMu.Unlock(); return a.nodeID }

func (a *Agent) staleExit() {
	log.Printf("stale_session: a newer session registered for %s; exiting with code 3", a.node)
	os.Exit(3)
}

func (a *Agent) register() {
	req := registerReq{NodeName: a.node, SessionID: a.session, AgentVersion: agentVersion,
		Runtime: runtimeInfo{Isolation: []string{"sandbox"}, RunscVersion: rt.RunscVersion(), Arch: goruntime.GOARCH}}
	if netOn {
		req.Runtime.Network = &netInfo{CIDR: rt.V4CIDR.String(), Gateway: rt.V4Gateway.String(), CIDR6: rt.ULA48 + ":1::/64"}
	}
	backoff := 500 * time.Millisecond
	for {
		var resp registerResp
		if _, err := a.post("/v1/node/register", req, &resp); err != nil {
			log.Printf("register: %v (retry in %s)", err, backoff)
			time.Sleep(backoff)
			backoff = min(backoff*2, 4*time.Second)
			continue
		}
		a.nodeID = resp.NodeID
		if resp.PollWaitMS > 0 {
			a.pollWait = time.Duration(resp.PollWaitMS) * time.Millisecond
		}
		if resp.HeartbeatMS > 0 {
			a.heartbeat = time.Duration(resp.HeartbeatMS) * time.Millisecond
		}
		log.Printf("registered node_id=%s session=%s after %s", a.nodeID, a.session, time.Since(a.tStart).Round(time.Millisecond))
		return
	}
}

func (a *Agent) pollLoop() error {
	var since int64
	backoff := 500 * time.Millisecond
	for {
		q := url.Values{}
		q.Set("node_id", a.getNodeID())
		q.Set("session_id", a.session)
		q.Set("since", fmt.Sprint(since))
		q.Set("wait_ms", fmt.Sprint(a.pollWait.Milliseconds()))
		resp, err := a.client.Get(a.server + "/v1/node/assignments?" + q.Encode())
		if err != nil {
			log.Printf("assignments: %v", err)
			time.Sleep(backoff)
			backoff = min(backoff*2, 4*time.Second)
			continue
		}
		rb, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		if resp.StatusCode == 409 && strings.Contains(string(rb), "stale_session") {
			a.staleExit()
		}
		if unknownNode(resp.StatusCode, rb) {
			a.reregister()
			continue
		}
		if resp.StatusCode != 200 {
			log.Printf("assignments: %d %s", resp.StatusCode, strings.TrimSpace(string(rb)))
			time.Sleep(backoff)
			backoff = min(backoff*2, 4*time.Second)
			continue
		}
		backoff = 500 * time.Millisecond
		var ar assignmentsResp
		if err := json.Unmarshal(rb, &ar); err != nil {
			log.Printf("assignments: bad body: %v", err)
			time.Sleep(time.Second)
			continue
		}
		if ar.Version != since {
			log.Printf("assignments version=%d instances=%d", ar.Version, len(ar.Instances))
		}
		since = ar.Version
		a.reconcile(ar.Instances)
	}
}

// reconcile compares the complete desired set with what the agent holds, by container ID.
func (a *Agent) reconcile(desired []assignment) {
	want := map[string]assignment{}
	for _, d := range desired {
		if d.Desired == "" || d.Desired == "running" {
			want[containerID(d)] = d
		}
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	for id, d := range want {
		if in, ok := a.insts[id]; ok {
			in.A.Workload.Revision = d.Workload.Revision
			continue
		}
		in := &inst{ID: id, A: d, State: "pulling"}
		a.insts[id] = in
		a.save(in)
		log.Printf("assign %s image=%s", id, d.Image)
		go a.start(in)
		a.markDirtyLocked()
	}
	for id, in := range a.insts {
		if _, ok := want[id]; ok || in.Stopping || in.gone {
			continue
		}
		in.Stopping = true
		a.save(in)
		log.Printf("unassigned %s (state %s): stopping", id, in.State)
		go a.stop(in)
	}
}

func (a *Agent) save(in *inst) {
	if in.gone {
		return
	}
	if err := rt.SaveMeta(in.ID, in); err != nil {
		log.Printf("save %s: %v", in.ID, err)
	}
}

func (a *Agent) setState(in *inst, f func()) {
	a.mu.Lock()
	f()
	a.save(in)
	a.markDirtyLocked()
	a.mu.Unlock()
}

func (a *Agent) start(in *inst) {
	t0 := time.Now()
	cached, err := rt.Pull(in.A.Image)
	tPull := time.Since(t0)
	if err != nil {
		log.Printf("pull %s failed after %s: %v", in.A.Image, tPull.Round(time.Millisecond), err)
		a.setState(in, func() { in.State = "failed"; in.Err = err.Error() })
		return
	}
	// A new generation takes over the instance's address: wait until every
	// other generation of the same instance is stopped and its namespace gone.
	tWait := time.Now()
	for i := 0; ; i++ {
		a.mu.Lock()
		busy := false
		for _, o := range a.insts {
			if o != in && o.A.InstanceID == in.A.InstanceID && !o.gone && (o.State == "starting" || o.State == "running" || o.Stopping) {
				busy = true
			}
		}
		stopping := in.Stopping
		a.mu.Unlock()
		if stopping {
			return
		}
		if !busy {
			break
		}
		if i%50 == 0 {
			log.Printf("%s waits for the previous generation of %s to stop", in.ID, in.A.InstanceID)
		}
		time.Sleep(100 * time.Millisecond)
	}
	waited := time.Since(tWait)
	spec := rt.Spec{Image: in.A.Image, Command: in.A.Command, Hostname: in.A.Workload.Name,
		MemoryBytes: in.A.MemoryBytes, Cgroup: rt.CgroupPath(in.ID)}
	for k, v := range in.A.Env {
		spec.Env = append(spec.Env, k+"="+v)
	}
	sort.Strings(spec.Env)
	var tNet time.Duration
	if netOn {
		v4, v6 := a.addresses(in)
		a.setState(in, func() { in.Addr4, in.Addr6 = v4.String(), v6.String() })
		t := time.Now()
		if err := rt.NetSetup(in.ID, v6, v4, 1500); err != nil {
			a.setState(in, func() { in.State = "failed"; in.Err = "network setup: " + err.Error() })
			return
		}
		tNet = time.Since(t)
		spec.NetNS = rt.NetNSPath(in.ID)
		spec.Resolvers = rt.Resolvers()
		host := in.A.Workload.Name
		if host == "" {
			host = "instance"
		}
		spec.Hosts = []string{"127.0.0.1\tlocalhost", "::1\tlocalhost ip6-localhost",
			v6.String() + "\t" + host, v4.String() + "\t" + host}
		for _, p := range in.A.Peers {
			if p.Address6 != "" {
				spec.Hosts = append(spec.Hosts, p.Address6+"\t"+p.Name)
			}
			if p.Address != "" {
				spec.Hosts = append(spec.Hosts, p.Address+"\t"+p.Name)
			}
		}
	}
	if err := rt.CgroupCreate(in.ID, in.A.MemoryBytes); err != nil {
		a.setState(in, func() { in.State = "failed"; in.Err = "cgroup: " + err.Error() })
		return
	}
	t1 := time.Now()
	err = rt.Prepare(in.ID, spec)
	tUnpack := time.Since(t1)
	if err != nil {
		a.setState(in, func() { in.State = "failed"; in.Err = err.Error() })
		return
	}
	a.mu.Lock()
	stopping := in.Stopping
	a.mu.Unlock()
	if stopping {
		return
	}
	rt.TruncateLog(in.ID)
	t2 := time.Now()
	if err := rt.Launch(in.ID); err != nil {
		a.setState(in, func() { in.State = "failed"; in.Err = err.Error() })
		return
	}
	a.setState(in, func() {
		in.State = "starting"
		in.Started = t2
		in.checkedAt, in.check = t2, "launched runsc run"
	})
	log.Printf("timing %s image=%s pull_ms=%d cached=%v wait_prev_gen_ms=%d net_setup_ms=%d unpack_ms=%d addr6=%s addr4=%s mem_limit=%d",
		in.ID, in.A.Image, tPull.Milliseconds(), cached, waited.Milliseconds(), tNet.Milliseconds(), tUnpack.Milliseconds(), in.Addr6, in.Addr4, in.A.MemoryBytes)
	go a.prober(in)
	// first output line, for the start-time measurement
	go func() {
		for i := 0; i < 300; i++ {
			if rt.LogSize(in.ID) > 0 {
				log.Printf("timing %s launch_to_first_output_ms=%d", in.ID, time.Since(t2).Milliseconds())
				return
			}
			time.Sleep(20 * time.Millisecond)
		}
	}()
}

// addresses: the IPv4 the control plane assigned (or one the agent picks),
// and the IPv6 derived from the instance ID. Both stay the same across
// generations of the instance.
func (a *Agent) addresses(in *inst) (netip.Addr, netip.Addr) {
	v6 := rt.Address6(in.A.InstanceID)
	if ad, err := netip.ParseAddr(in.A.Address); err == nil {
		if ad.Is4() {
			return ad, v6
		}
		return a.pickV4(in), ad // an IPv6 address from the control plane wins
	}
	return a.pickV4(in), v6
}

func (a *Agent) pickV4(in *inst) netip.Addr {
	a.mu.Lock()
	defer a.mu.Unlock()
	used := map[string]bool{}
	for _, o := range a.insts {
		if o.A.InstanceID == in.A.InstanceID {
			if o != in && o.Addr4 != "" { // the previous generation's address
				return netip.MustParseAddr(o.Addr4)
			}
			continue
		}
		if !o.gone && o.Addr4 != "" {
			used[o.Addr4] = true
		}
		if o.A.Address != "" {
			used[o.A.Address] = true
		}
	}
	return rt.PickV4(in.A.InstanceID, used)
}

func (in *inst) readinessSpec() readinessSpec {
	r := readinessSpec{Type: "none", PeriodMS: 1000, TimeoutMS: 500}
	if in.A.Readiness != nil {
		r = *in.A.Readiness
	} else if len(in.A.Ports) > 0 || in.A.Port > 0 {
		// round-2 control plane: no readiness field, but a declared port
		r.Type = "tcp"
	}
	if r.Type == "tcp" && len(r.Ports) == 0 {
		r.Ports = in.A.Ports
		if len(r.Ports) == 0 && in.A.Port > 0 {
			r.Ports = []int{in.A.Port}
		}
	}
	if in.A.Lifecycle == "job" || len(r.Ports) == 0 {
		r.Type = "none"
	}
	if r.PeriodMS <= 0 {
		r.PeriodMS = 1000
	}
	if r.TimeoutMS <= 0 {
		r.TimeoutMS = 500
	}
	return r
}

// prober probes the declared ports at the instance's address every period,
// from launch until the process ends. It never acts on the result.
func (a *Agent) prober(in *inst) {
	a.mu.Lock()
	if in.probing {
		a.mu.Unlock()
		return
	}
	in.probing = true
	spec := in.readinessSpec()
	addr6, addr4 := in.Addr6, in.Addr4
	a.mu.Unlock()
	defer func() { a.mu.Lock(); in.probing = false; a.mu.Unlock() }()
	if spec.Type != "tcp" || !netOn {
		a.mu.Lock()
		in.portsOK = true
		a.updateReadyLocked(in)
		a.mu.Unlock()
		return
	}
	timeout := time.Duration(spec.TimeoutMS) * time.Millisecond
	for {
		a.mu.Lock()
		live := !in.gone && !in.Stopping && (in.State == "starting" || in.State == "running")
		a.mu.Unlock()
		if !live {
			return
		}
		var res []portResult
		ok := true
		var reasons []string
		for _, p := range spec.Ports {
			r := portResult{Port: p}
			err := dial(addr6, p, timeout)
			if err == nil {
				r.Accepting = true
			} else {
				r.Error = err.Error()
				ok = false
			}
			if addr4 != "" {
				if e4 := dial(addr4, p, timeout); e4 == nil {
					r.IPv4 = "accepting"
				} else {
					r.IPv4 = e4.Error()
				}
			}
			if !r.Accepting {
				why := fmt.Sprintf("port %d: %s at %s", p, r.Error, addr6)
				if r.IPv4 == "accepting" {
					why += fmt.Sprintf(" (accepts at the IPv4 address %s only: the process listens on IPv4 only)", addr4)
				}
				reasons = append(reasons, why)
			}
			res = append(res, r)
		}
		now := time.Now()
		// When not ready, look inside (at most every 5 s): what listens, what runs.
		var listening []int
		var lerr string
		var procs []string
		diag := false
		a.mu.Lock()
		diag = !ok && now.Sub(in.diagAt) >= 5*time.Second && in.State == "running"
		a.mu.Unlock()
		if diag {
			l, err := rt.Listening(in.ID)
			listening = l
			if err != nil {
				lerr = err.Error()
			}
			ps := rt.PS(in.ID)
			if len(ps) > 11 {
				ps = ps[:11]
			}
			procs = ps
		}
		a.mu.Lock()
		in.lastProbe, in.portRes, in.portsOK = now, res, ok
		in.probes++
		in.reason = strings.Join(reasons, "; ")
		if diag {
			in.diagAt, in.listening, in.listenErr, in.procs = now, listening, lerr, procs
		}
		if ok {
			in.procs, in.listening, in.listenErr = nil, nil, ""
		}
		a.updateReadyLocked(in)
		a.mu.Unlock()
		time.Sleep(time.Duration(spec.PeriodMS) * time.Millisecond)
	}
}

func dial(addr string, port int, timeout time.Duration) error {
	c, err := net.DialTimeout("tcp", net.JoinHostPort(addr, fmt.Sprint(port)), timeout)
	if err != nil {
		var ne net.Error
		if errors.As(err, &ne) && ne.Timeout() {
			return fmt.Errorf("timeout after %s", timeout)
		}
		if errors.Is(err, syscall.ECONNREFUSED) {
			return errors.New("connection refused")
		}
		if errors.Is(err, syscall.EHOSTUNREACH) || errors.Is(err, syscall.ENETUNREACH) {
			return errors.New("unreachable")
		}
		return err
	}
	c.Close()
	return nil
}

// updateReadyLocked recomputes ready = running and every port accepting; a change is reported at once.
func (a *Agent) updateReadyLocked(in *inst) {
	r := in.State == "running" && in.portsOK && !in.Stopping
	if r != in.ready || in.readySince.IsZero() {
		if r != in.ready {
			log.Printf("ready %s %v -> %v (%s)", in.ID, in.ready, r, in.reason)
		}
		in.ready = r
		in.readySince = time.Now()
		a.markDirtyLocked()
		if r && !in.readyLogged && !in.Started.IsZero() {
			in.readyLogged = true
			log.Printf("timing %s launch_to_ready_ms=%d probes=%d", in.ID, time.Since(in.Started).Milliseconds(), in.probes)
		}
	}
}

func (a *Agent) stop(in *inst) {
	rt.Stop(in.ID, 5*time.Second)
	code, ok := rt.ExitCode(in.ID)
	m := rt.CgroupMem(in.ID)
	rt.Remove(in.ID) // also the network namespace and the cgroup
	a.setState(in, func() {
		a.memLocked(in, m, time.Now())
		in.ready = false
		in.checkedAt, in.check = time.Now(), "stopped by the agent: exit file read, container, namespace and cgroup removed"
		if in.State != "exited" && in.State != "failed" {
			in.State = "stopped"
			if ok {
				c := code
				in.Exit = &c
			}
			if in.Finished.IsZero() && !in.Started.IsZero() {
				in.Finished = time.Now()
			}
		}
		in.gone = true
		in.reported = false
	})
	log.Printf("stopped and removed %s", in.ID)
}

// watcher moves starting -> running after 1 s, notices exits (the exit file,
// every 200 ms), samples the cgroup's memory and OOM count, and asks runsc
// for the state of each live container every second.
func (a *Agent) watcher() {
	n := 0
	for range time.Tick(200 * time.Millisecond) {
		n++
		a.mu.Lock()
		var live []*inst
		for _, in := range a.insts {
			if !in.Stopping && !in.gone && (in.State == "starting" || in.State == "running") {
				live = append(live, in)
			}
		}
		a.mu.Unlock()
		states := map[*inst]string{}
		if n%5 == 0 {
			for _, in := range live {
				states[in] = rt.Status(in.ID) // an exec of runsc: once a second
			}
		}
		mems := map[*inst]rt.Mem{}
		for _, in := range live {
			mems[in] = rt.CgroupMem(in.ID)
		}
		now := time.Now()
		a.mu.Lock()
		for _, in := range live {
			if in.Stopping || in.gone {
				continue
			}
			a.memLocked(in, mems[in], now)
			check := "exit file absent"
			if st, ok := states[in]; ok {
				in.runscAt, in.runscState = now, st
			}
			if code, done := rt.ExitCode(in.ID); done {
				c := code
				in.State, in.Exit, in.Finished = "exited", &c, time.Now()
				check = fmt.Sprintf("exit file read: status %d", code)
				log.Printf("exited %s code=%d after %s oom_kills=%d peak=%d", in.ID, code, time.Since(in.Started).Round(time.Millisecond), in.OOMCount, in.Mem.Peak)
				a.updateReadyLocked(in)
				a.save(in)
				a.markDirtyLocked()
			} else if in.State == "starting" && time.Since(in.Started) >= time.Second {
				in.State = "running"
				in.runningAt = now
				a.updateReadyLocked(in)
				a.save(in)
				a.markDirtyLocked()
			}
			in.checkedAt, in.check = now, check
		}
		a.mu.Unlock()
	}
}

// memLocked records a memory sample; a new OOM kill is reported at once.
func (a *Agent) memLocked(in *inst, m rt.Mem, now time.Time) {
	if !m.OK {
		return
	}
	cur := m.Current
	in.Mem, in.MemAt = m, now
	in.Mem.Current = cur
	if m.OOMKill > in.OOMCount {
		in.OOMCount, in.OOMAt = m.OOMKill, now
		log.Printf("oom %s: memory.events oom_kill=%d limit=%d peak=%d", in.ID, m.OOMKill, m.Limit, m.Peak)
		a.save(in)
		a.markDirtyLocked()
	}
}

func (a *Agent) markDirty() { a.mu.Lock(); a.markDirtyLocked(); a.mu.Unlock() }
func (a *Agent) markDirtyLocked() {
	select {
	case a.dirty <- struct{}{}:
	default:
	}
}

func (a *Agent) snapshot() ([]observation, []*inst) {
	a.mu.Lock()
	defer a.mu.Unlock()
	var obs []observation
	var included []*inst
	ids := make([]string, 0, len(a.insts))
	for id := range a.insts {
		ids = append(ids, id)
	}
	sort.Strings(ids)
	for _, id := range ids {
		in := a.insts[id]
		if in.gone && in.reported {
			continue
		}
		o := observation{InstanceID: in.A.InstanceID, PlacementGeneration: in.A.PlacementGeneration,
			Revision: in.A.Workload.Revision, ContainerID: in.ID, State: in.State,
			StartedAt: ts(in.Started), FinishedAt: ts(in.Finished), ExitCode: in.Exit, Error: in.Err,
			LastOutput: rt.Tail(in.ID, 20, 300), Address: in.Addr4, Address6: in.Addr6}
		if !in.checkedAt.IsZero() {
			o.Evidence = &evidence{CheckedAt: ts(in.checkedAt), Check: in.check, RunscStateAt: ts(in.runscAt), RunscState: in.runscState}
		}
		if in.State != "pulling" && in.State != "failed" {
			sp := in.readinessSpec()
			r := in.ready
			o.Ready = &r
			ro := &readinessObs{Ready: r, Reason: in.reason, Since: ts(in.readySince), LastProbeAt: ts(in.lastProbe),
				Probes: in.probes, Ports: in.portRes, Listening: in.listening, ListenErr: in.listenErr, Type: sp.Type, PeriodMS: sp.PeriodMS}
			switch {
			case in.State != "running" && in.State != "starting":
				ro.Reason = "process not running"
			case in.State == "starting":
				ro.Reason = "process started less than 1 s ago"
			case r:
				ro.Reason = ""
			}
			o.Readiness = ro
			if !r && in.State == "running" {
				o.Processes = in.procs
			}
		}
		if in.Mem.OK {
			o.Memory = &memObs{LimitBytes: in.A.MemoryBytes, PeakBytes: in.Mem.Peak, CurrentBytes: in.Mem.Current,
				LimitHits: in.Mem.MaxHits, SampledAt: ts(in.MemAt)}
			if in.State != "running" && in.State != "starting" {
				o.Memory.CurrentBytes = 0
			}
			o.OOM = &oomObs{Killed: in.OOMCount > 0, Count: in.OOMCount, At: ts(in.OOMAt),
				Source: "cgroup memory.events oom_kill of the sandbox's cgroup (the host kernel's memcg OOM killer; which process it killed is not visible from the node)"}
			if in.OOMCount == 0 {
				o.OOM.Source = "cgroup memory.events oom_kill"
			}
		}
		if o.LastOutput == nil {
			o.LastOutput = []string{}
		}
		obs = append(obs, o)
		included = append(included, in)
	}
	if obs == nil {
		obs = []observation{}
	}
	return obs, included
}

// reporter sends a full report on every change and every heartbeat, retrying
// a failed report with the same body and seq.
func (a *Agent) reporter() {
	tick := time.NewTicker(a.heartbeat)
	for {
		select {
		case <-a.dirty:
		case <-tick.C:
		}
		obs, included := a.snapshot()
		a.seq++
		req := reportReq{NodeID: a.getNodeID(), SessionID: a.session, Seq: a.seq, SentAt: ts(time.Now()), Observations: obs, AgentStartedAt: ts(a.tStart)}
		backoff := 500 * time.Millisecond
		for {
			var resp reportResp
			req.NodeID = a.getNodeID() // same seq and body; node ID only changes if a re-register changed it
			_, err := a.post("/v1/node/reports", req, &resp)
			if err == nil {
				for _, s := range resp.Stale {
					log.Printf("report seq=%d: stale %s g%d (%s)", a.seq, s.InstanceID, s.PlacementGeneration, s.Reason)
				}
				break
			}
			log.Printf("report seq=%d: %v (retry in %s)", a.seq, err, backoff)
			time.Sleep(backoff)
			backoff = min(backoff*2, 4*time.Second)
		}
		if !a.first && len(obs) > 0 {
			a.first = true
			log.Printf("timing first_report_with_instance seq=%d since_agent_start_ms=%d", a.seq, time.Since(a.tStart).Milliseconds())
		}
		a.mu.Lock()
		for _, in := range included {
			if in.gone {
				in.reported = true
				if a.insts[in.ID] == in {
					delete(a.insts, in.ID)
				}
			}
		}
		a.mu.Unlock()
	}
}
