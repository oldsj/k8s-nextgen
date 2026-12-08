// Package nodeagent is the tracer bullet's node agent: it registers with the
// control plane, long-polls its complete desired set, runs each instance under
// gVisor through internal/runtime, and reports observations. PROTOCOL.md is the
// contract. Standard library only. Throwaway spike code.
package nodeagent

import (
	"bytes"
	"crypto/rand"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"os"
	goruntime "runtime"
	"sort"
	"strings"
	"sync"
	"time"

	rt "tracerbullet/internal/runtime"
)

const agentVersion = "tb-0.1"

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
}

type reportReq struct {
	NodeID       string        `json:"node_id"`
	SessionID    string        `json:"session_id"`
	Seq          int64         `json:"seq"`
	SentAt       string        `json:"sent_at"`
	Observations []observation `json:"observations"`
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
	// not persisted
	gone     bool // removed from the machine; drop after the next report
	reported bool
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
	network := fs.String("network", "none", "runsc --network value (none or host)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	rt.Root = *root
	rt.RunscFlags = []string{"--network=" + *network}
	if err := rt.Init(); err != nil {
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

// adopt reloads what a previous session left on the machine, so a restart
// neither loses nor duplicates a running container.
func (a *Agent) adopt() {
	running := map[string]bool{}
	for _, id := range rt.List("tb-") {
		running[id] = rt.Status(id) == "running"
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
		a.insts[id] = &in
		log.Printf("adopt %s state=%s", id, in.State)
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
	t1 := time.Now()
	err = rt.Prepare(in.ID, rt.Spec{Image: in.A.Image, Command: in.A.Command, Hostname: in.A.Workload.Name})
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
	a.setState(in, func() { in.State = "starting"; in.Started = t2 })
	log.Printf("timing %s image=%s pull_ms=%d cached=%v unpack_ms=%d", in.ID, in.A.Image, tPull.Milliseconds(), cached, tUnpack.Milliseconds())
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

func (a *Agent) stop(in *inst) {
	rt.Stop(in.ID, 5*time.Second)
	code, ok := rt.ExitCode(in.ID)
	rt.Remove(in.ID)
	a.setState(in, func() {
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

// watcher moves starting -> running after 1 s and notices exits.
func (a *Agent) watcher() {
	for range time.Tick(200 * time.Millisecond) {
		a.mu.Lock()
		for _, in := range a.insts {
			if in.Stopping || in.gone {
				continue
			}
			switch in.State {
			case "starting", "running":
				if code, done := rt.ExitCode(in.ID); done {
					c := code
					in.State, in.Exit, in.Finished = "exited", &c, time.Now()
					log.Printf("exited %s code=%d after %s", in.ID, code, time.Since(in.Started).Round(time.Millisecond))
					a.save(in)
					a.markDirtyLocked()
				} else if in.State == "starting" && time.Since(in.Started) >= time.Second {
					in.State = "running"
					a.save(in)
					a.markDirtyLocked()
				}
			}
		}
		a.mu.Unlock()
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
			LastOutput: rt.Tail(in.ID, 20, 300)}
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
		req := reportReq{NodeID: a.getNodeID(), SessionID: a.session, Seq: a.seq, SentAt: ts(time.Now()), Observations: obs}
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
