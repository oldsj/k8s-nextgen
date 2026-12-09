// Package nodeproto is the node protocol: every message, defined once as Go types, and the
// frames that carry them. The control plane, the fake node and the node agent import this one
// package, so a field renamed on one side breaks the build on the other.
//
// This file holds every message and nothing else. The JSON tag on each field is its name on
// the wire. Check enforces four rules on this file's types, and SchemaHash names it.
package nodeproto

import (
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/rev"
)

// SessionNo is a session number: the recovery generation, the leader's Raft term and a
// counter, compared in that order and shown as "1.5.3".
type SessionNo struct {
	Gen  rev.Gen `json:"gen"`
	Term uint64  `json:"term"`
	N    uint64  `json:"n"`
}

// Msg is the frame union: exactly one field is set.
type Msg struct {
	Hello   *Hello   `json:"hello,omitempty"`
	Welcome *Welcome `json:"welcome,omitempty"`
	Refused *Refused `json:"refused,omitempty"`
	Assign  *Assign  `json:"assign,omitempty"`
	Report  *Report  `json:"report,omitempty"`
	Ack     *Ack     `json:"ack,omitempty"`
	Ping    *Ping    `json:"ping,omitempty"`
}

// Hello is the agent's first frame on a connection.
type Hello struct {
	Node        string      `json:"node"`
	Incarnation ident.ID    `json:"incarnation"`
	Agent       string      `json:"agent"` // version
	Capability  int         `json:"capability"`
	Schema      string      `json:"schema"` // "sha256:..."
	Inventory   []Execution `json:"inventory"`
	// The protocol versions the agent speaks, and its release. An agent from before
	// version ranges sends none of the three; zeros read as version 1 of release 1 (Negotiate).
	ProtocolMin int `json:"protocol_min"`
	ProtocolMax int `json:"protocol_max"`
	Release     int `json:"release"`
}

// Welcome opens the session.
type Welcome struct {
	Session        SessionNo `json:"session"`
	PingMs         int64     `json:"ping_ms"`
	SilenceMs      int64     `json:"silence_ms"`   // the agent reconnects after this long without a frame
	ReconnectMs    int64     `json:"reconnect_ms"` // backoff base, doubling, full jitter
	ReconnectCapMs int64     `json:"reconnect_cap_ms"`
	Protocol       int       `json:"protocol"`        // the version chosen for this session
	ClusterVersion int       `json:"cluster_version"` // the agent takes no work if its release is above this plus one
}

// Refused refuses a session; the control plane closes the connection after it.
type Refused struct {
	Code         string `json:"code"` // S0101 to S0107
	Message      string `json:"message"`
	RetryAfterMs int64  `json:"retry_after_ms"`
	StopAll      bool   `json:"stop_all"` // S0102: stop every instance, then exit
}

// Assign is every instance the node should run.
type Assign struct {
	Session   SessionNo    `json:"session"`
	Version   uint64       `json:"version"`
	Instances []Assignment `json:"instances"`
}

// Assignment is one instance at one placement generation.
type Assignment struct {
	Instance      ident.ID          `json:"instance"`
	Name          string            `json:"name"` // "api/0"
	Workload      ident.ID          `json:"workload"`
	WorkloadName  string            `json:"workload_name"` // the fake node's script is keyed by it
	Generation    int64             `json:"generation"`
	Placement     ident.ID          `json:"placement"`
	Image         string            `json:"image"`
	Command       []string          `json:"command"`
	Port          *int              `json:"port"`
	Memory        int64             `json:"memory"`
	Env           map[string]string `json:"env"`
	Lifecycle     string            `json:"lifecycle"`
	ReadyWithinMs int64             `json:"ready_within_ms"` // live: read from the workload, not the placement
	StopGraceMs   int64             `json:"stop_grace_ms"`
}

// Report is the agent's full inventory: one entry per execution it holds.
type Report struct {
	Session       SessionNo   `json:"session"`
	Seq           uint64      `json:"seq"`
	Echo          uint64      `json:"echo"` // the last Ping tick received; 0 is the Welcome
	AssignVersion uint64      `json:"assign_version"`
	Executions    []Execution `json:"executions"`
}

// Execution is what the agent observes of one execution of an instance.
type Execution struct {
	Instance       ident.ID     `json:"instance"`
	Generation     int64        `json:"generation"`
	State          string       `json:"state"`        // "pulling" | "running" | "exited" | "failed" | "stopped"
	UpMs           int64        `json:"up_ms"`        // how long the main process has run, on the agent's clock
	Ready          bool         `json:"ready"`        // the agent's judgment: up at least MinUp and every declared port accepting
	ReadyForMs     int64        `json:"ready_for_ms"` // continuous, on the agent's clock
	EverReady      bool         `json:"ever_ready"`   // in this execution
	MaxReadyForMs  int64        `json:"max_ready_for_ms"`
	PortsAccepting []PortResult `json:"ports_accepting"` // step 8 renames this field
	Listening      []int        `json:"listening"`
	Exit           *Exit        `json:"exit"`
	MemoryLimit    int64        `json:"memory_limit"`
	MemoryPeak     int64        `json:"memory_peak"`
	PullError      string       `json:"pull_error"`
	Output         []string     `json:"output"` // the last five lines
}

// PortResult is one declared port's check.
type PortResult struct {
	Port      int    `json:"port"`
	Accepting bool   `json:"accepting"`
	Error     string `json:"error"`
}

// Exit is how an execution's main process ended.
type Exit struct {
	Code      int    `json:"code"`
	OOMKilled bool   `json:"oom_killed"`
	Process   string `json:"process"`
	RanMs     int64  `json:"ran_ms"`
}

// Ack acknowledges a report, with the executions it refused.
type Ack struct {
	Session SessionNo     `json:"session"`
	Seq     uint64        `json:"seq"`
	Refused []ItemRefused `json:"refused"`
}

// ItemRefused is one execution a report named that counted for nothing.
type ItemRefused struct {
	Instance ident.ID `json:"instance"`
	Code     string   `json:"code"` // E0102 | E0106
	Message  string   `json:"message"`
}

// Ping is the keepalive. A report echoes its tick.
type Ping struct {
	Tick uint64 `json:"tick"`
}

// Compare orders session numbers by generation, then term, then counter.
func (a SessionNo) Compare(b SessionNo) int {
	switch {
	case a.Gen != b.Gen:
		return cmp(uint64(a.Gen), uint64(b.Gen))
	case a.Term != b.Term:
		return cmp(a.Term, b.Term)
	}
	return cmp(a.N, b.N)
}

func cmp(a, b uint64) int {
	if a < b {
		return -1
	}
	if a > b {
		return 1
	}
	return 0
}

// String gives "1.5.3".
func (a SessionNo) String() string { return fmt.Sprintf("%d.%d.%d", a.Gen, a.Term, a.N) }

func (a SessionNo) IsZero() bool { return a == SessionNo{} }
