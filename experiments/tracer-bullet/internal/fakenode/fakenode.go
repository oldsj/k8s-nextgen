// Package fakenode is a scripted node speaking the node protocol (PROTOCOL.md).
package fakenode

import (
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"tracerbullet/internal/store"
)

type inst struct {
	ID       string
	Gen      int
	Rev      int
	Name     string
	Behavior string
	Assigned time.Time
	State    string
	Started  time.Time
	Finished time.Time
	Exit     *int
	Err      string
	Output   []string
	Removed  bool
	// Round 3.
	Ports      []int
	MemBytes   int64
	Env        map[string]string
	Address    string
	Peers      []fpeer
	Ready      bool
	ReadyAt    time.Time
	Probes     int
	Listening  []int
	Reason     string
	PortRes    []map[string]any
	Peak       int64
	OOM        map[string]any
	UpReported bool
}

type fpeer struct {
	Name     string `json:"name"`
	Address  string `json:"address"`
	Address6 string `json:"address6"`
}

func (i *inst) cid() string { return fmt.Sprintf("tb-%s-g%d", i.ID, i.Gen) }

type node struct {
	server, name, session, nodeID string
	script                        map[string]string
	mu                            sync.Mutex
	insts                         map[string]*inst
	seq                           int64
	heartbeat                     time.Duration
	rmu                           sync.Mutex
}

func post(url string, body, out any) (int, error) {
	b, _ := json.Marshal(body)
	resp, err := http.Post(url, "application/json", bytes.NewReader(b))
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	if out != nil {
		json.NewDecoder(resp.Body).Decode(out)
	}
	return resp.StatusCode, nil
}

// Main runs the fake node until killed.
func Main(args []string) error {
	fs := flag.NewFlagSet("fakenode", flag.ExitOnError)
	server := fs.String("server", "http://127.0.0.1:7480", "control plane")
	name := fs.String("node", "fake-node", "node name")
	script := fs.String("script", "", "behavior by workload name: hello=ok,crash=exit:1,slow=late:20s,bad=fail")
	fs.Parse(args)
	n := &node{server: *server, name: *name, session: store.RandHex(8), script: map[string]string{}, insts: map[string]*inst{}}
	for _, kv := range strings.Split(*script, ",") {
		if k, v, ok := strings.Cut(kv, "="); ok {
			n.script[k] = v
		}
	}
	var reg regResp
	n.register(&reg)
	n.nodeID, n.heartbeat = reg.NodeID, time.Duration(reg.HeartbeatMs)*time.Millisecond
	log.Printf("fakenode: registered %s as %s session %s", n.name, n.nodeID, n.session)
	go n.poll()
	go n.tick()
	select {}
}

type regResp struct {
	NodeID      string `json:"node_id"`
	HeartbeatMs int    `json:"heartbeat_ms"`
}

func (n *node) register(reg *regResp) {
	for {
		code, err := post(n.server+"/v1/node/register", map[string]any{"node_name": n.name, "session_id": n.session,
			"agent_version": "tb-fake-0.3", "runtime": map[string]any{"isolation": []string{"sandbox"}, "arch": "fake",
				"network": map[string]any{"cidr": "10.88.0.0/24", "gateway": "10.88.0.1"}}}, reg)
		if err == nil && code == 200 {
			return
		}
		time.Sleep(500 * time.Millisecond)
	}
}

func (n *node) poll() {
	var since uint64
	for {
		url := fmt.Sprintf("%s/v1/node/assignments?node_id=%s&session_id=%s&since=%d&wait_ms=20000", n.server, n.nodeID, n.session, since)
		resp, err := http.Get(url)
		if err != nil {
			time.Sleep(time.Second)
			continue
		}
		if resp.StatusCode == 409 {
			log.Fatalf("fakenode: stale_session, exiting")
		}
		if resp.StatusCode == 404 {
			resp.Body.Close()
			log.Printf("fakenode: server does not know this node (restarted?); registering again, same session")
			var reg regResp
			n.register(&reg)
			time.Sleep(200 * time.Millisecond)
			continue
		}
		var set struct {
			Version   uint64 `json:"version"`
			Instances []struct {
				InstanceID string `json:"instance_id"`
				Gen        int    `json:"placement_generation"`
				Workload   struct {
					Name     string `json:"name"`
					Revision int    `json:"revision"`
				} `json:"workload"`
				Image       string            `json:"image"`
				Desired     string            `json:"desired"`
				Ports       []int             `json:"ports"`
				Port        int               `json:"port"`
				MemoryBytes int64             `json:"memory_bytes"`
				Env         map[string]string `json:"env"`
				Address     string            `json:"address"`
				Peers       []fpeer           `json:"peers"`
			} `json:"instances"`
		}
		json.NewDecoder(resp.Body).Decode(&set)
		resp.Body.Close()
		since = set.Version
		n.mu.Lock()
		want := map[string]bool{}
		for _, a := range set.Instances {
			i := &inst{ID: a.InstanceID, Gen: a.Gen, Rev: a.Workload.Revision, Name: a.Workload.Name,
				Ports: a.Ports, MemBytes: a.MemoryBytes, Env: a.Env, Address: a.Address, Peers: a.Peers}
			if i.Ports == nil && a.Port != 0 {
				i.Ports = []int{a.Port}
			}
			if cur, ok := n.insts[i.cid()]; ok {
				cur.Peers = a.Peers // a peer's address can arrive after we started; the fake /etc/hosts is live
			}
			if a.Desired != "running" {
				continue
			}
			want[i.cid()] = true
			if _, ok := n.insts[i.cid()]; !ok {
				i.Behavior = n.script[i.Name]
				if i.Behavior == "" {
					i.Behavior = "ok"
				}
				i.Assigned, i.State = time.Now(), "pulling"
				n.insts[i.cid()] = i
				log.Printf("fakenode: assigned %s (%s rev %d, %s) behavior %s", i.cid(), i.Name, i.Rev, a.Image, i.Behavior)
			}
		}
		for cid, i := range n.insts {
			if !want[cid] && !i.Removed {
				if i.State == "running" || i.State == "pulling" || i.State == "starting" {
					i.State, i.Finished = "stopped", time.Now()
					c := 143
					i.Exit = &c
				}
				i.Removed = true
				log.Printf("fakenode: unassigned %s, %s", cid, i.State)
			}
		}
		n.mu.Unlock()
		n.report()
	}
}

// behave resolves a scripted behavior against the assignment, like a real program
// would: needenv:V exits 1 unless V is set; oom:M exits 137 for memory when M MiB
// exceed the limit; listen:P listens on P only; waitfor:W waits until W is ready.
func (n *node) behave(i *inst) (string, string) {
	beh, arg, _ := strings.Cut(i.Behavior, ":")
	switch beh {
	case "needenv":
		if _, ok := i.Env[arg]; !ok {
			return "exit", "1"
		}
		return "ok", ""
	case "oom", "oomchild":
		mb, _ := strconv.Atoi(arg)
		if i.MemBytes > 0 && int64(mb)<<20 > i.MemBytes {
			return beh, arg
		}
		return "ok", ""
	}
	return beh, arg
}

func (n *node) readyByName(name string) bool {
	for _, j := range n.insts {
		if j.Name == name && !j.Removed && j.State == "running" && j.Ready {
			return true
		}
	}
	return false
}

func (n *node) tick() {
	t := time.NewTicker(100 * time.Millisecond)
	last := time.Now()
	for range t.C {
		changed := false
		n.mu.Lock()
		for _, i := range n.insts {
			if i.Removed {
				continue
			}
			el := time.Since(i.Assigned)
			beh, arg := n.behave(i)
			switch {
			case i.State == "pulling" && el >= 300*time.Millisecond:
				if beh == "fail" {
					i.State, i.Err = "failed", "skopeo: reading manifest 0 in docker.io/library/does-not-exist-tb: requested access to the resource is denied"
				} else {
					i.State, i.Started = "running", time.Now()
					i.Output = []string{"hello from fake-node", fmt.Sprintf("listening on %v", i.Ports)}
					switch beh {
					case "exit":
						if arg == "0" {
							i.Output = []string{"Hello from the fake node: a job that exits 0"}
						} else {
							i.Output = []string{"starting", "FATAL: environment variable DB_HOST is not set"}
						}
					case "listen":
						i.Output = []string{"serving on " + arg}
					case "oom", "oomchild":
						i.Output = []string{"allocating " + arg + " MiB"}
					case "waitfor":
						i.Output = []string{"waiting for " + arg}
					}
				}
				changed = true
			case i.State == "running" && beh == "exit" && el >= 800*time.Millisecond:
				code, _ := strconv.Atoi(arg)
				i.State, i.Exit, i.Finished = "exited", &code, time.Now()
				changed = true
			case i.State == "running" && beh == "oom" && el >= 800*time.Millisecond:
				code := 137
				i.State, i.Exit, i.Finished = "exited", &code, time.Now()
				i.Peak = i.MemBytes
				i.OOM = map[string]any{"killed": true, "count": 1, "process": "sh", "pid": 1, "at": ts(time.Now())}
				changed = true
			case i.State == "running" && beh == "oomchild" && i.OOM == nil && el >= 800*time.Millisecond:
				i.Peak = i.MemBytes
				i.OOM = map[string]any{"killed": true, "count": 1, "process": "dd", "pid": 7, "at": ts(time.Now())}
				i.Output = append(i.Output, "Killed")
				changed = true
			}
			if i.State == "running" {
				// The readiness probe: every declared port must be listened on.
				listening := i.Ports
				if !i.UpReported && time.Since(i.Started) >= 1100*time.Millisecond {
					i.UpReported, changed = true, true // the agent reports when a process has run 1 s
				}
				switch beh {
				case "exit", "oom":
					listening = nil // it exits before it listens
				case "listen":
					p, _ := strconv.Atoi(arg)
					listening = []int{p}
				case "waitfor":
					listening = nil
					if n.readyByName(arg) {
						listening = i.Ports
						if len(i.Output) < 2 {
							i.Output = append(i.Output, arg+" is up", fmt.Sprintf("listening on %v", i.Ports))
						}
					}
				}
				ready, reason := true, ""
				var pr []map[string]any
				for _, p := range i.Ports {
					ok := false
					for _, l := range listening {
						ok = ok || l == p
					}
					r := map[string]any{"port": p, "accepting": ok}
					if !ok {
						r["error"] = "connection refused"
						if ready {
							ready, reason = false, fmt.Sprintf("port %d: connection refused", p)
						}
					}
					pr = append(pr, r)
				}
				i.Probes++
				i.Listening, i.PortRes = listening, pr
				if ready != i.Ready || i.ReadyAt.IsZero() {
					if ready != i.Ready {
						changed = true
					}
					i.Ready, i.ReadyAt, i.Reason = ready, time.Now(), reason
				}
				i.Reason = reason
				if i.Peak == 0 {
					i.Peak = 12 << 20
				}
			} else {
				i.Ready = false
			}
		}
		n.mu.Unlock()
		if changed || time.Since(last) >= n.heartbeat {
			last = time.Now()
			n.report()
		}
	}
}

func ts(t time.Time) string {
	if t.IsZero() {
		return ""
	}
	return t.UTC().Format(time.RFC3339Nano)
}

func (n *node) report() {
	n.rmu.Lock()
	defer n.rmu.Unlock()
	n.mu.Lock()
	n.seq++
	var obs []map[string]any
	for cid, i := range n.insts {
		beh, arg, _ := strings.Cut(i.Behavior, ":")
		if beh == "late" {
			d, _ := time.ParseDuration(arg)
			if time.Since(i.Assigned) < d {
				continue
			}
		}
		if i.Removed {
			delete(n.insts, cid) // report the final state once
		}
		o := map[string]any{"instance_id": i.ID, "placement_generation": i.Gen, "revision": i.Rev,
			"container_id": cid, "state": i.State, "started_at": ts(i.Started), "finished_at": ts(i.Finished),
			"exit_code": i.Exit, "error": i.Err, "last_output": i.Output,
			"address": i.Address, "ready": i.State == "running" && i.Ready,
			"memory": map[string]any{"limit_bytes": i.MemBytes, "peak_bytes": i.Peak, "current_bytes": 0}}
		if i.Address != "" {
			o["address6"] = "fd54:9f6f:1b55::" + i.Address[strings.LastIndex(i.Address, ".")+1:]
		}
		if !i.Started.IsZero() {
			o["readiness"] = map[string]any{"ready": i.State == "running" && i.Ready, "reason": i.Reason, "since": ts(i.ReadyAt),
				"last_probe_at": ts(time.Now()), "probes": i.Probes, "ports": i.PortRes, "listening": i.Listening}
			if !i.Ready && i.State == "running" {
				o["processes"] = []string{"PID 1 sh -c " + i.Behavior}
			}
		}
		if i.OOM != nil {
			o["oom"] = i.OOM
		}
		obs = append(obs, o)
	}
	body := map[string]any{"node_id": n.nodeID, "session_id": n.session, "seq": n.seq, "sent_at": ts(time.Now()), "observations": obs}
	n.mu.Unlock()
	if obs == nil {
		body["observations"] = []any{}
	}
	var resp struct {
		Stale []map[string]any `json:"stale"`
	}
	for backoff := 500 * time.Millisecond; ; backoff = min(backoff*2, 4*time.Second) {
		code, err := post(n.server+"/v1/node/reports", body, &resp)
		if err == nil && code == 404 {
			var reg regResp
			n.register(&reg)
			continue
		}
		if err == nil && code == 200 {
			if len(resp.Stale) > 0 {
				log.Printf("fakenode: server marks stale: %v", resp.Stale)
			}
			return
		}
		time.Sleep(backoff)
	}
}
