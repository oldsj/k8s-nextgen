// Package controllers holds the node registry, the observation cache (not in the log),
// the scheduler and the outcome controller.
package controllers

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"sync"
	"time"

	"tracerbullet/internal/store"
)

// Admission serializes plan-validate-propose-wait for changesets and decisions alike.
var Admission sync.Mutex

type Node struct {
	ID           string    `json:"node_id"`
	Name         string    `json:"node_name"`
	Session      string    `json:"session_id"`
	RegisteredAt time.Time `json:"registered_at"`
	LastReport   time.Time `json:"last_report"`
	LastSeq      int64     `json:"last_seq"`
	Runtime      any       `json:"runtime,omitempty"`
}

// Observation as sent by a node, plus the stamps the server adds.
type Observation struct {
	InstanceID   string    `json:"instance_id"`
	Generation   int       `json:"placement_generation"`
	Revision     int       `json:"revision"`
	ContainerID  string    `json:"container_id"`
	State        string    `json:"state"`
	StartedAt    string    `json:"started_at,omitempty"`
	FinishedAt   string    `json:"finished_at,omitempty"`
	ExitCode     *int      `json:"exit_code,omitempty"`
	Error        string    `json:"error,omitempty"`
	LastOutput   []string  `json:"last_output,omitempty"`
	NodeID       string    `json:"node_id"`
	NodeName     string    `json:"node_name"`
	SessionID    string    `json:"session_id"`
	Seq          int64     `json:"seq"`
	ReceivedAt   time.Time `json:"received_at"`
	FirstRunning time.Time `json:"first_running_at,omitempty"` // server clock
	PrevState    string    `json:"prev_state,omitempty"`
	Stale        string    `json:"stale,omitempty"` // reason when it does not count
	// Round 3 (PROTOCOL.md section 4.3).
	Address   string     `json:"address,omitempty"`
	Address6  string     `json:"address6,omitempty"`
	Ready     *bool      `json:"ready,omitempty"`
	Readiness *Readiness `json:"readiness,omitempty"`
	Processes []string   `json:"processes,omitempty"`
	Memory    *MemoryObs `json:"memory,omitempty"`
	OOM       *OOMObs    `json:"oom,omitempty"`
	// Server clock: when this execution was first heard in a terminal state.
	TerminalAt time.Time `json:"terminal_at,omitempty"`
	OOMSeenAt  time.Time `json:"oom_seen_at,omitempty"` // when the oom count last rose
}

type PortProbe struct {
	Port      int    `json:"port"`
	Accepting bool   `json:"accepting"`
	Error     string `json:"error,omitempty"`
	IPv4      *bool  `json:"ipv4_accepting,omitempty"`
}

type Readiness struct {
	Ready       bool        `json:"ready"`
	Reason      string      `json:"reason,omitempty"`
	Since       string      `json:"since,omitempty"`
	LastProbeAt string      `json:"last_probe_at,omitempty"`
	Probes      int         `json:"probes,omitempty"`
	Ports       []PortProbe `json:"ports,omitempty"`
	Listening   []int       `json:"listening,omitempty"`
}

type MemoryObs struct {
	LimitBytes   int64 `json:"limit_bytes"`
	PeakBytes    int64 `json:"peak_bytes"`
	CurrentBytes int64 `json:"current_bytes"`
}

type OOMObs struct {
	Killed  bool   `json:"killed"`
	Count   int    `json:"count"`
	Process string `json:"process,omitempty"`
	PID     int    `json:"pid,omitempty"`
	At      string `json:"at,omitempty"`
}

func terminal(state string) bool { return state == "exited" || state == "failed" || state == "stopped" }

type State struct {
	S     *store.Store
	mu    sync.Mutex
	nodes map[string]*Node // by name
	// Round 3 (verifier break 11): sessions that were replaced, per node name. An
	// old session may not make itself current again. In memory only, like sessions.
	replaced map[string]map[string]bool
	// Restart policy (round 3).
	BackoffBase time.Duration
	NoRestart   bool
	obs         map[string]*Observation
	Kick        chan struct{}
	changed     chan struct{} // closed on observation change
}

func NewState(s *store.Store) *State {
	return &State{S: s, nodes: map[string]*Node{}, obs: map[string]*Observation{}, replaced: map[string]map[string]bool{},
		BackoffBase: 5 * time.Second,
		Kick:        make(chan struct{}, 1), changed: make(chan struct{})}
}

func (st *State) kick() {
	select {
	case st.Kick <- struct{}{}:
	default:
	}
}

func NodeID(name string) string {
	h := sha256.Sum256([]byte(name))
	return "node_" + hex.EncodeToString(h[:6])
}

// Register makes session the node's current session. It returns nil if the
// session was already replaced by a newer one (round 3, verifier break 11).
func (st *State) Register(name, session string, runtime any) *Node {
	st.mu.Lock()
	defer st.mu.Unlock()
	if st.replaced[name][session] {
		return nil
	}
	n, ok := st.nodes[name]
	if !ok || n.Session != session {
		if ok {
			if st.replaced[name] == nil {
				st.replaced[name] = map[string]bool{}
			}
			st.replaced[name][n.Session] = true
		}
		n = &Node{ID: NodeID(name), Name: name, Session: session, RegisteredAt: time.Now().UTC(), Runtime: runtime}
		st.nodes[name] = n
	} else if runtime != nil {
		n.Runtime = runtime
	}
	st.kick()
	c := *n
	return &c
}

// NodeCIDR is the instance subnet the node announced at register, or "".
func (n *Node) NodeCIDR() string {
	m, _ := n.Runtime.(map[string]any)
	net, _ := m["network"].(map[string]any)
	c, _ := net["cidr"].(string)
	return c
}

// NodeByID returns a copy of the node, or nil.
func (st *State) NodeByID(id string) *Node {
	st.mu.Lock()
	defer st.mu.Unlock()
	for _, n := range st.nodes {
		if n.ID == id {
			c := *n
			return &c
		}
	}
	return nil
}

// AnyNode returns the one registered node (the spike has one), or nil.
func (st *State) AnyNode() *Node {
	st.mu.Lock()
	defer st.mu.Unlock()
	for _, n := range st.nodes {
		c := *n
		return &c
	}
	return nil
}

func obsKey(inst string, gen int) string {
	b, _ := json.Marshal([]any{inst, gen})
	return string(b)
}

type StaleRef struct {
	InstanceID string `json:"instance_id"`
	Generation int    `json:"placement_generation"`
	Reason     string `json:"reason"`
}

// Report stores a node's observations. It returns stale markers and whether the
// session is stale altogether.
func (st *State) Report(nodeID, session string, seq int64, obs []Observation) (stale []StaleRef, oldSession bool) {
	st.mu.Lock()
	var node *Node
	for _, n := range st.nodes {
		if n.ID == nodeID {
			node = n
		}
	}
	if node == nil || node.Session != session {
		st.mu.Unlock()
		for _, o := range obs {
			stale = append(stale, StaleRef{o.InstanceID, o.Generation, "old_session"})
		}
		return stale, true
	}
	if seq <= node.LastSeq {
		st.mu.Unlock()
		return nil, false // duplicate, acked
	}
	node.LastSeq = seq
	node.LastReport = time.Now().UTC()
	nodeName := node.Name
	st.mu.Unlock()

	// Classify against the current decisions (outside the lock: reads the store).
	for i := range obs {
		o := &obs[i]
		inst, _ := st.S.One(`id=? AND kind='instance'`, o.InstanceID)
		if inst == nil {
			o.Stale = "unknown_instance"
		} else {
			var f InstanceFields
			json.Unmarshal(inst.Fields, &f)
			if inst.Retired {
				o.Stale = "retired"
			} else if f.PlacementGeneration != o.Generation {
				o.Stale = "old_generation"
			} else if f.NodeID != nodeID {
				// Round 3 (verifier break 12): evidence must come from the placed node.
				o.Stale = "wrong_node"
			}
		}
		if o.Stale != "" {
			stale = append(stale, StaleRef{o.InstanceID, o.Generation, o.Stale})
		}
	}

	now := time.Now().UTC()
	st.mu.Lock()
	changed := false
	for _, o := range obs {
		o.NodeID, o.NodeName, o.SessionID, o.Seq, o.ReceivedAt = nodeID, nodeName, session, seq, now
		k := obsKey(o.InstanceID, o.Generation)
		prev := st.obs[k]
		if o.Stale == "wrong_node" {
			continue // never stored under the placed execution's key
		}
		if prev != nil && prev.SessionID == session {
			o.FirstRunning = prev.FirstRunning
			o.TerminalAt = prev.TerminalAt
			o.OOMSeenAt = prev.OOMSeenAt
			o.PrevState = prev.PrevState
			if prev.State != o.State {
				o.PrevState = prev.State
			}
		}
		if o.State == "running" && o.FirstRunning.IsZero() {
			o.FirstRunning = now
		}
		if o.OOM != nil && o.OOM.Count > 0 && (prev == nil || prev.OOM == nil || prev.OOM.Count < o.OOM.Count || prev.SessionID != session) {
			if prev == nil || prev.SessionID != session || prev.OOM == nil || prev.OOM.Count < o.OOM.Count {
				o.OOMSeenAt = now
				changed = true
			}
		}
		if terminal(o.State) && o.TerminalAt.IsZero() {
			o.TerminalAt = now
		}
		if prev == nil || prev.State != o.State || prev.SessionID != session || readyOf(prev) != readyOf(&o) {
			changed = true
		}
		oc := o
		st.obs[k] = &oc
	}
	if changed {
		close(st.changed)
		st.changed = make(chan struct{})
	}
	st.mu.Unlock()
	return stale, false
}

// Obs returns a copy of the observation for an execution, or nil.
func (st *State) Obs(inst string, gen int) *Observation {
	st.mu.Lock()
	defer st.mu.Unlock()
	o := st.obs[obsKey(inst, gen)]
	if o == nil {
		return nil
	}
	c := *o
	return &c
}

// ObsFor returns every observation of an instance, any generation.
func (st *State) ObsFor(inst string) []Observation {
	st.mu.Lock()
	defer st.mu.Unlock()
	var out []Observation
	for _, o := range st.obs {
		if o.InstanceID == inst {
			out = append(out, *o)
		}
	}
	return out
}

func readyOf(o *Observation) string {
	if o.Ready == nil {
		return "?"
	}
	return fmt.Sprint(*o.Ready)
}

// Counts says whether an observation counts toward current health, and why not.
// Round 3: the observation must also come from the node the instance is placed on.
func (st *State) Counts(o *Observation, currentGen int, placedNode string) (bool, string) {
	if o.Generation != currentGen {
		return false, "old_generation"
	}
	if placedNode != "" && o.NodeID != placedNode {
		return false, "wrong_node"
	}
	n := st.NodeByID(o.NodeID)
	if n == nil || n.Session != o.SessionID {
		return false, "old_session"
	}
	if time.Since(o.ReceivedAt) > ObsExpiry {
		return false, "unknown (no report for " + time.Since(o.ReceivedAt).Round(time.Second).String() + ")"
	}
	return true, ""
}

const ObsExpiry = 15 * time.Second

// FreshFor: a report older than this cannot decide ready or converged (round 3,
// verifier break 9). One heartbeat (5 s) plus slack.
const FreshFor = 6 * time.Second
