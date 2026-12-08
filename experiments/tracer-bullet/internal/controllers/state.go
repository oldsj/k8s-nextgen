// Package controllers holds the node registry, the observation cache (not in the log),
// the scheduler and the outcome controller.
package controllers

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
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
	InstanceID   string   `json:"instance_id"`
	Generation   int      `json:"placement_generation"`
	Revision     int      `json:"revision"`
	ContainerID  string   `json:"container_id"`
	State        string   `json:"state"`
	StartedAt    string   `json:"started_at,omitempty"`
	FinishedAt   string   `json:"finished_at,omitempty"`
	ExitCode     *int     `json:"exit_code,omitempty"`
	Error        string   `json:"error,omitempty"`
	LastOutput   []string `json:"last_output,omitempty"`
	NodeID       string   `json:"node_id"`
	NodeName     string   `json:"node_name"`
	SessionID    string   `json:"session_id"`
	Seq          int64    `json:"seq"`
	ReceivedAt   time.Time `json:"received_at"`
	FirstRunning time.Time `json:"first_running_at,omitempty"` // server clock
	PrevState    string   `json:"prev_state,omitempty"`
	Stale        string   `json:"stale,omitempty"` // reason when it does not count
}

type State struct {
	S       *store.Store
	mu      sync.Mutex
	nodes   map[string]*Node // by name
	obs     map[string]*Observation
	Kick    chan struct{}
	changed chan struct{} // closed on observation change
}

func NewState(s *store.Store) *State {
	return &State{S: s, nodes: map[string]*Node{}, obs: map[string]*Observation{},
		Kick: make(chan struct{}, 1), changed: make(chan struct{})}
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

// Register makes session the node's current session.
func (st *State) Register(name, session string, runtime any) *Node {
	st.mu.Lock()
	defer st.mu.Unlock()
	n, ok := st.nodes[name]
	if !ok || n.Session != session {
		n = &Node{ID: NodeID(name), Name: name, Session: session, RegisteredAt: time.Now().UTC(), Runtime: runtime}
		st.nodes[name] = n
	}
	st.kick()
	return n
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
		if prev != nil && prev.SessionID == session {
			o.FirstRunning = prev.FirstRunning
			o.PrevState = prev.PrevState
			if prev.State != o.State {
				o.PrevState = prev.State
			}
		}
		if o.State == "running" && o.FirstRunning.IsZero() {
			o.FirstRunning = now
		}
		if prev == nil || prev.State != o.State || prev.SessionID != session {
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

// Counts says whether an observation counts toward current health, and why not.
func (st *State) Counts(o *Observation, currentGen int) (bool, string) {
	if o.Generation != currentGen {
		return false, "old_generation"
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
