// Command stubcp is a stub control plane for the node protocol (PROTOCOL.md).
// It serves fixed, timed assignment lists per scenario, prints one JSON line per
// request and response to stdout (the transcript), and at the end checks the
// reports it received against the scenario's expectation and prints PASS or
// FAIL to stderr (exit status 0 or 1). Throwaway spike code.
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	rt "tracerbullet/internal/runtime"
)

const helloCmd = "echo hello from $(uname -sr); exec sleep 86400"

type inst struct {
	InstanceID          string         `json:"instance_id"`
	PlacementGeneration int            `json:"placement_generation"`
	Workload            map[string]any `json:"workload"`
	Image               string         `json:"image"`
	Command             []string       `json:"command"`
	Port                int            `json:"port,omitempty"`
	Desired             string         `json:"desired"`
	// round 3
	Ports       []int             `json:"ports,omitempty"`
	Readiness   map[string]any    `json:"readiness,omitempty"`
	MemoryBytes int64             `json:"memory_bytes,omitempty"`
	Address     string            `json:"address,omitempty"`
	Peers       []map[string]any  `json:"peers,omitempty"`
	Env         map[string]string `json:"env,omitempty"`
	Lifecycle   string            `json:"lifecycle,omitempty"`
}

// svc is a round-3 assignment: declared ports with a tcp readiness check.
func svc(id string, gen int, name string, ports []int, cmd string) inst {
	i := mk(id, gen, name, busybox, []string{"sh", "-c", cmd})
	i.Port, i.Ports = 0, ports
	if len(ports) > 0 {
		i.Port = ports[0]
		i.Readiness = map[string]any{"type": "tcp", "ports": ports, "period_ms": 1000, "timeout_ms": 500}
	} else {
		i.Readiness = map[string]any{"type": "none"}
	}
	i.Lifecycle = "service"
	return i
}

type step struct {
	after time.Duration
	list  []inst
}

func mk(id string, gen int, name, image string, cmd []string) inst {
	return inst{InstanceID: id, PlacementGeneration: gen, Image: image, Command: cmd, Port: 8080, Desired: "running",
		Workload: map[string]any{"id": "obj_w" + name, "tenant": "root/demo", "name": name, "revision": gen}}
}

var busybox = "docker.io/library/busybox:1.37"

func scenarios() map[string][]step {
	hello := mk("obj_hello0000000001", 1, "hello", busybox, []string{"sh", "-c", helloCmd})
	crash := mk("obj_crash0000000001", 1, "crash", busybox,
		[]string{"sh", "-c", "echo starting; echo FATAL: environment variable DB_HOST is not set >&2; exit 1"})
	bad := mk("obj_badimg000000001", 1, "badimage", "docker.io/library/does-not-exist-tb:0", nil)
	r1 := mk("obj_regen0000000001", 1, "regen", busybox, []string{"sh", "-c", helloCmd})
	r2 := r1
	r2.PlacementGeneration = 2
	r2.Workload = map[string]any{"id": "obj_wregen", "tenant": "root/demo", "name": "regen", "revision": 2}
	job := mk("obj_job000000000001", 1, "job", "docker.io/library/hello-world:latest", nil)
	steady := mk("obj_steady000000001", 1, "steady", busybox, []string{"sh", "-c", helloCmd})
	// round 3
	serve := "echo serving on 8080; exec nc -lk -p 8080 -e echo hello-from-web"
	ready := svc("obj_ready0000000001", 1, "web", []int{8080}, serve)
	wrong := svc("obj_wrongport000001", 1, "wrongport", []int{8080}, "echo serving on 9090; exec nc -lk -p 9090 -e echo hi")
	late := svc("obj_late00000000001", 1, "late", []int{8080},
		"echo listening after 3 s, stopping at 8 s; sleep 3; nc -lk -p 8080 -e echo hi & sleep 5; kill $!; echo stopped listening; exec sleep 86400")
	alloc := `awk "BEGIN{while(1){a[n++]=sprintf(\"%1048576s\",\"\"); if(n%8==0){print n \" MiB\"; fflush()}; system(\"sleep 0.02\")}}"`
	oom := svc("obj_oom000000000001", 1, "oom", nil, "echo allocating 1 MiB per 20 ms; exec "+alloc)
	oom.MemoryBytes = 64 << 20
	oomh := svc("obj_oomhelper000001", 1, "oomhelper", nil, "echo main stays; "+alloc+"; echo helper ended with $?; exec sleep 86400")
	oomh.MemoryBytes = 64 << 20
	peerA := svc("obj_peera0000000001", 1, "api", []int{8080}, serve)
	peerA.Address = "10.88.0.20"
	peerB := svc("obj_peerb0000000001", 1, "client", nil,
		"cat /etc/hosts; while true; do echo \"api over IPv4 name: $(nc -w 2 api 8080 </dev/null)\"; echo \"api over IPv6: $(nc -w 2 $API6 8080 </dev/null)\"; echo \"internet: $(wget -q -T 5 -O- http://example.com/ 2>&1 | grep -o '<title>[^<]*' | head -1)\"; sleep 3; done")
	peerB.Address = "10.88.0.21"
	peerB.Peers = []map[string]any{{"name": "api", "address": "10.88.0.20", "ports": []int{8080}}}
	peerB.Env = map[string]string{"API6": rt.Address6("obj_peera0000000001").String()}
	re1 := svc("obj_restart00000001", 1, "restart", []int{8080}, serve)
	re2 := re1
	re2.PlacementGeneration = 2
	return map[string][]step{
		"hello":    {{0, []inst{hello}}, {10 * time.Second, nil}},
		"crash":    {{0, []inst{crash}}},
		"badimage": {{0, []inst{bad}}},
		"regen":    {{0, []inst{r1}}, {8 * time.Second, []inst{r2}}},
		"job":      {{0, []inst{job}}},
		"steady":   {{0, []inst{steady}}},
		// round 3
		"ready":     {{0, []inst{ready}}},
		"wrongport": {{0, []inst{wrong}}},
		"late":      {{0, []inst{late}}},
		"oom":       {{0, []inst{oom}}},
		"oomhelper": {{0, []inst{oomh}}},
		"peers":     {{0, []inst{peerA, peerB}}},
		"restart3":  {{0, []inst{re1}}, {8 * time.Second, []inst{re2}}},
	}
}

type obs struct {
	InstanceID          string   `json:"instance_id"`
	PlacementGeneration int      `json:"placement_generation"`
	ContainerID         string   `json:"container_id"`
	State               string   `json:"state"`
	StartedAt           string   `json:"started_at"`
	ExitCode            *int     `json:"exit_code"`
	Error               string   `json:"error"`
	LastOutput          []string `json:"last_output"`
	Address             string   `json:"address"`
	Address6            string   `json:"address6"`
	Ready               *bool    `json:"ready"`
	Readiness           *struct {
		Reason    string `json:"reason"`
		Listening []int  `json:"listening"`
		Since     string `json:"since"`
	} `json:"readiness"`
	Processes []string `json:"processes"`
	Memory    *struct {
		LimitBytes int64 `json:"limit_bytes"`
		PeakBytes  int64 `json:"peak_bytes"`
	} `json:"memory"`
	OOM *struct {
		Killed bool  `json:"killed"`
		Count  int64 `json:"count"`
	} `json:"oom"`
	Evidence *struct {
		CheckedAt string `json:"checked_at"`
		Check     string `json:"check"`
	} `json:"evidence"`
}

type report struct {
	NodeID       string `json:"node_id"`
	SessionID    string `json:"session_id"`
	Seq          int64  `json:"seq"`
	Observations []obs  `json:"observations"`
}

type server struct {
	mu       sync.Mutex
	steps    []step
	t0       time.Time // first register
	session  string
	sessions []string
	seen     map[string]bool // session/seq
	reports  []report
	out      *json.Encoder
	changed  chan struct{}
}

func (s *server) version() (int, []inst) {
	if s.t0.IsZero() {
		return 0, nil
	}
	v, list := 1, s.steps[0].list
	for i, st := range s.steps {
		if time.Since(s.t0) >= st.after {
			v, list = i+1, st.list
		}
	}
	if list == nil {
		list = []inst{}
	}
	return v, list
}

func (s *server) log(r *http.Request, req json.RawMessage, status int, resp any) {
	line := map[string]any{"at": time.Now().UTC().Format(time.RFC3339Nano), "method": r.Method, "path": r.URL.Path,
		"status": status, "resp": resp}
	if r.URL.RawQuery != "" {
		line["query"] = r.URL.RawQuery
	}
	if len(req) > 0 {
		line["req"] = req
	}
	s.mu.Lock()
	s.out.Encode(line)
	s.mu.Unlock()
}

func reply(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(v)
}

func main() {
	listen := flag.String("listen", "127.0.0.1:7491", "listen address")
	name := flag.String("scenario", "hello", "hello, crash, badimage, regen, job or steady")
	dur := flag.Duration("duration", 0, "run time before the check (default per scenario)")
	sessions := flag.Int("expect-sessions", 1, "steady: sessions that must report the same running container")
	flag.Parse()
	sc, ok := scenarios()[*name]
	if !ok {
		fmt.Fprintln(os.Stderr, "unknown scenario", *name)
		os.Exit(2)
	}
	if *dur == 0 {
		*dur = map[string]time.Duration{"hello": 20 * time.Second, "crash": 15 * time.Second, "badimage": 20 * time.Second,
			"regen": 22 * time.Second, "job": 30 * time.Second, "steady": 60 * time.Second,
			"ready": 12 * time.Second, "wrongport": 15 * time.Second, "late": 14 * time.Second, "oom": 12 * time.Second,
			"oomhelper": 12 * time.Second, "peers": 16 * time.Second, "restart3": 20 * time.Second}[*name]
	}
	s := &server{steps: sc, seen: map[string]bool{}, out: json.NewEncoder(os.Stdout), changed: make(chan struct{})}

	http.HandleFunc("POST /v1/node/register", func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		var req struct {
			NodeName  string `json:"node_name"`
			SessionID string `json:"session_id"`
		}
		json.Unmarshal(body, &req)
		s.mu.Lock()
		if s.t0.IsZero() {
			s.t0 = time.Now()
			go s.ticker()
		}
		if s.session != req.SessionID {
			s.session = req.SessionID
			s.sessions = append(s.sessions, req.SessionID)
		}
		s.mu.Unlock()
		resp := map[string]any{"node_id": "node_" + req.NodeName, "session_id": req.SessionID, "poll_wait_ms": 20000, "heartbeat_ms": 5000}
		s.log(r, body, 200, resp)
		reply(w, 200, resp)
	})

	http.HandleFunc("GET /v1/node/assignments", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		since, _ := strconv.Atoi(q.Get("since"))
		wait, _ := strconv.Atoi(q.Get("wait_ms"))
		deadline := time.After(time.Duration(wait) * time.Millisecond)
		for {
			s.mu.Lock()
			if !s.known(q.Get("session_id")) {
				s.mu.Unlock()
				resp := map[string]any{"error": "unknown_node"}
				s.log(r, nil, 404, resp)
				reply(w, 404, resp)
				return
			}
			if q.Get("session_id") != s.session {
				s.mu.Unlock()
				resp := map[string]any{"error": "stale_session"}
				s.log(r, nil, 409, resp)
				reply(w, 409, resp)
				return
			}
			v, list := s.version()
			ch := s.changed
			s.mu.Unlock()
			if v > since || wait == 0 {
				resp := map[string]any{"version": v, "instances": list}
				s.log(r, nil, 200, resp)
				reply(w, 200, resp)
				return
			}
			select {
			case <-ch:
			case <-deadline:
				wait = 0
			case <-r.Context().Done():
				return
			}
		}
	})

	http.HandleFunc("POST /v1/node/reports", func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		var rep report
		json.Unmarshal(body, &rep)
		s.mu.Lock()
		if !s.known(rep.SessionID) {
			s.mu.Unlock()
			resp := map[string]any{"error": "unknown_node"}
			s.log(r, body, 404, resp)
			reply(w, 404, resp)
			return
		}
		key := fmt.Sprintf("%s/%d", rep.SessionID, rep.Seq)
		dup := s.seen[key]
		s.seen[key] = true
		_, list := s.version()
		cur := s.session
		if !dup {
			s.reports = append(s.reports, rep)
		}
		s.mu.Unlock()
		stale := []map[string]any{}
		for _, o := range rep.Observations {
			reason := ""
			if rep.SessionID != cur {
				reason = "old_session"
			} else {
				reason = "unknown_instance"
				for _, a := range list {
					if a.InstanceID == o.InstanceID {
						reason = ""
						if a.PlacementGeneration != o.PlacementGeneration {
							reason = "old_generation"
						}
					}
				}
			}
			if reason != "" {
				stale = append(stale, map[string]any{"instance_id": o.InstanceID, "placement_generation": o.PlacementGeneration, "reason": reason})
			}
		}
		resp := map[string]any{"ack_seq": rep.Seq, "stale": stale}
		if dup {
			resp["duplicate"] = true
		}
		s.log(r, body, 200, resp)
		reply(w, 200, resp)
	})

	go func() {
		if err := http.ListenAndServe(*listen, nil); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(2)
		}
	}()
	fmt.Fprintf(os.Stderr, "stubcp: scenario %s on %s for %s after first register\n", *name, *listen, *dur)
	for {
		time.Sleep(200 * time.Millisecond)
		s.mu.Lock()
		started := !s.t0.IsZero() && time.Since(s.t0) >= *dur
		s.mu.Unlock()
		if started {
			break
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	problems := check(*name, s.reports, *sessions)
	if len(problems) == 0 {
		fmt.Fprintf(os.Stderr, "PASS %s (%d reports, sessions %d)\n", *name, len(s.reports), len(s.sessions))
		os.Exit(0)
	}
	fmt.Fprintf(os.Stderr, "FAIL %s: %s\n", *name, strings.Join(problems, "; "))
	os.Exit(1)
}

// known: the stub has seen this session register (a restarted stub knows none,
// like a control plane that keeps nodes in memory).
func (s *server) known(session string) bool {
	for _, x := range s.sessions {
		if x == session {
			return true
		}
	}
	return false
}

// ticker wakes long polls when the scheduled list changes.
func (s *server) ticker() {
	last := 0
	for range time.Tick(100 * time.Millisecond) {
		s.mu.Lock()
		v, _ := s.version()
		if v != last {
			last = v
			close(s.changed)
			s.changed = make(chan struct{})
		}
		s.mu.Unlock()
	}
}

func has(lines []string, sub string) bool {
	for _, l := range lines {
		if strings.Contains(l, sub) {
			return true
		}
	}
	return false
}

// check returns what the reports failed to show.
func check(name string, reps []report, wantSessions int) []string {
	var p []string
	seenState := map[string]obs{} // container/state -> last observation
	seqOK := true
	last := map[string]int64{}
	for _, r := range reps {
		if r.Seq <= last[r.SessionID] {
			seqOK = false
		}
		last[r.SessionID] = r.Seq
		for _, o := range r.Observations {
			seenState[o.ContainerID+"/"+o.State] = o
		}
	}
	if !seqOK {
		p = append(p, "seq not increasing within a session")
	}
	get := func(cid, state string) (obs, bool) { o, ok := seenState[cid+"/"+state]; return o, ok }
	switch name {
	case "hello", "steady":
		cid := "tb-obj_hello0000000001-g1"
		if name == "steady" {
			cid = "tb-obj_steady000000001-g1"
		}
		o, ok := get(cid, "running")
		if !ok || !has(o.LastOutput, "hello from Linux") {
			p = append(p, "no running observation with the hello line")
		}
		if name == "hello" {
			if _, ok := get(cid, "stopped"); !ok {
				p = append(p, "no stopped observation after unassignment")
			}
		} else {
			// the same container (same started_at) reported running by each session
			starts := map[string]bool{}
			sess := map[string]bool{}
			for _, r := range reps {
				for _, o := range r.Observations {
					if o.ContainerID == cid && o.State == "running" {
						sess[r.SessionID] = true
						starts[o.StartedAt] = true
					}
				}
			}
			if len(sess) < wantSessions {
				p = append(p, fmt.Sprintf("running reported by %d sessions, want %d", len(sess), wantSessions))
			}
			if len(starts) != 1 {
				p = append(p, fmt.Sprintf("%d different started_at values: the container was restarted or duplicated", len(starts)))
			}
		}
	case "crash":
		o, ok := get("tb-obj_crash0000000001-g1", "exited")
		if !ok || o.ExitCode == nil || *o.ExitCode != 1 {
			p = append(p, "no exited observation with exit_code 1")
		} else if !has(o.LastOutput, "starting") || !has(o.LastOutput, "DB_HOST is not set") {
			p = append(p, fmt.Sprintf("last_output missing a line: %q", o.LastOutput))
		}
	case "badimage":
		o, ok := get("tb-obj_badimg000000001-g1", "failed")
		if !ok || o.Error == "" {
			p = append(p, "no failed observation with an error")
		}
	case "regen":
		if _, ok := get("tb-obj_regen0000000001-g1", "running"); !ok {
			p = append(p, "g1 never running")
		}
		if _, ok := get("tb-obj_regen0000000001-g1", "stopped"); !ok {
			p = append(p, "g1 never stopped")
		}
		if _, ok := get("tb-obj_regen0000000001-g2", "running"); !ok {
			p = append(p, "g2 never running")
		}
	case "ready":
		o, ok := find(reps, "tb-obj_ready0000000001-g1", func(o obs) bool { return o.State == "running" && o.Ready != nil && *o.Ready })
		if !ok {
			p = append(p, "never running and ready")
		} else if o.Address6 == "" || o.Address == "" || o.Evidence == nil {
			p = append(p, "ready observation without address, address6 or evidence")
		}
	case "wrongport":
		o, ok := find(reps, "tb-obj_wrongport000001-g1", func(o obs) bool {
			return o.State == "running" && o.Ready != nil && !*o.Ready && o.Readiness != nil && hasInt(o.Readiness.Listening, 9090)
		})
		if !ok {
			p = append(p, "no running, not-ready observation listing 9090 as listening")
		} else if !strings.Contains(o.Readiness.Reason, "8080") || len(o.Processes) == 0 {
			p = append(p, "reason does not name 8080, or no processes: "+o.Readiness.Reason)
		}
		if _, bad := find(reps, "tb-obj_wrongport000001-g1", func(o obs) bool { return o.Ready != nil && *o.Ready }); bad {
			p = append(p, "reported ready")
		}
	case "late":
		cid := "tb-obj_late00000000001-g1"
		seq := []bool{}
		for _, r := range reps {
			for _, o := range r.Observations {
				if o.ContainerID == cid && o.State == "running" && o.Ready != nil && (len(seq) == 0 || seq[len(seq)-1] != *o.Ready) {
					seq = append(seq, *o.Ready)
				}
			}
		}
		if fmt.Sprint(seq) != "[false true false]" {
			p = append(p, fmt.Sprintf("ready sequence %v, want [false true false]", seq))
		}
	case "oom":
		o, ok := find(reps, "tb-obj_oom000000000001-g1", func(o obs) bool { return o.State == "exited" })
		if !ok || o.ExitCode == nil || *o.ExitCode != 137 || o.OOM == nil || !o.OOM.Killed || o.Memory == nil || o.Memory.PeakBytes < o.Memory.LimitBytes*9/10 {
			p = append(p, "no exited 137 with oom.killed and peak near the limit")
		}
	case "oomhelper":
		if _, ok := find(reps, "tb-obj_oomhelper000001-g1", func(o obs) bool {
			return o.State == "running" && o.OOM != nil && o.OOM.Killed && has(o.LastOutput, "helper ended with 137")
		}); !ok {
			p = append(p, "no running observation with oom.killed and the helper's 137")
		}
	case "peers":
		if _, ok := find(reps, "tb-obj_peera0000000001-g1", func(o obs) bool { return o.Ready != nil && *o.Ready && o.Address == "10.88.0.20" }); !ok {
			p = append(p, "api never ready at 10.88.0.20")
		}
		o, ok := find(reps, "tb-obj_peerb0000000001-g1", func(o obs) bool {
			return has(o.LastOutput, "api over IPv4 name: hello-from-web") && has(o.LastOutput, "api over IPv6: hello-from-web")
		})
		if !ok {
			p = append(p, "client did not reach api over both families")
		} else if !has(o.LastOutput, "internet: <title>") {
			p = append(p, "client did not reach the internet (outbound IPv4 through SNAT)")
		}
	case "restart3":
		o1, ok1 := find(reps, "tb-obj_restart00000001-g1", func(o obs) bool { return o.Ready != nil && *o.Ready })
		o2, ok2 := find(reps, "tb-obj_restart00000001-g2", func(o obs) bool { return o.Ready != nil && *o.Ready })
		if !ok1 || !ok2 {
			p = append(p, "a generation never ready")
		} else if o1.Address6 != o2.Address6 || o1.Address != o2.Address {
			p = append(p, fmt.Sprintf("address changed across generations: %s %s -> %s %s", o1.Address6, o1.Address, o2.Address6, o2.Address))
		}
		if _, ok := get("tb-obj_restart00000001-g1", "stopped"); !ok {
			p = append(p, "g1 never stopped")
		}
	case "job":
		o, ok := get("tb-obj_job000000000001-g1", "exited")
		if !ok || o.ExitCode == nil || *o.ExitCode != 0 || !has(o.LastOutput, "Hello from Docker") {
			p = append(p, "no exited observation with exit_code 0 and the hello-world text")
		}
	}
	return p
}

// find returns the last observation of the container that matches.
func find(reps []report, cid string, f func(obs) bool) (obs, bool) {
	var got obs
	ok := false
	for _, r := range reps {
		for _, o := range r.Observations {
			if o.ContainerID == cid && f(o) {
				got, ok = o, true
			}
		}
	}
	return got, ok
}

func hasInt(xs []int, x int) bool {
	for _, v := range xs {
		if v == x {
			return true
		}
	}
	return false
}
