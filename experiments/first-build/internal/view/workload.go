package view

import (
	"time"

	"github.com/oldsj/k8s-nextgen/internal/evidence"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// Workload is a workload's view: its revision, readiness from evidence, its instance and
// placement from decisions, and its current outcome. Slice 6 adds diagnoses.
type Workload struct {
	Name     string    `json:"name"`
	ID       string    `json:"id"`
	Tenant   string    `json:"tenant"`
	Rev      string    `json:"rev"`
	State    string    `json:"state"`
	Ready    string    `json:"ready"` // ready | not ready | unknown
	Health   *Health   `json:"health,omitempty"`
	Instance *Instance `json:"instance,omitempty"`
	Outcome  *Outcome  `json:"outcome,omitempty"`
	Flips    int       `json:"flips"`
}

type Health struct {
	Node       string `json:"node"`
	Session    string `json:"session"`
	Seq        uint64 `json:"seq"`
	AgeMs      int64  `json:"age_ms"`
	ReadyForMs int64  `json:"ready_for_ms"`
	State      string `json:"exec_state"`
}

type Instance struct {
	ID           string            `json:"id"`
	Name         string            `json:"name"`
	Node         string            `json:"node"`
	Generation   int64             `json:"generation"`
	State        string            `json:"state"`
	Failures     int64             `json:"failures"`
	BackoffMs    int64             `json:"backoff_ms"`
	BackoffUntil int64             `json:"backoff_until,omitempty"` // unix milliseconds
	Placement    string            `json:"placement"`
	PlacedAt     string            `json:"placed_at"` // the log index of the current placement
	LastEnd      map[string]string `json:"last_end,omitempty"`
}

type Outcome struct {
	ID        string            `json:"id"`
	Changeset string            `json:"changeset"`
	State     string            `json:"state"`
	TargetRev string            `json:"target_rev"`
	Reason    string            `json:"reason,omitempty"`
	Evidence  map[string]string `json:"evidence,omitempty"`
}

// BuildWorkload reads one workload's view.
func BuildWorkload(v store.View, k Kinds, ev *evidence.Store, flipWindow time.Duration, w store.Object) (Workload, error) {
	out := Workload{Name: w.Name, ID: w.ID.String(), Rev: w.Rev.String(), State: w.State.String(), Ready: evidence.Unknown}
	if t, err := v.TenantByID(w.Tenant); err == nil {
		out.Tenant = t.Path
	}
	inst, has, err := InstanceOf(v, k, w.ID)
	if err != nil {
		return out, err
	}
	if has {
		in := &Instance{ID: inst.ID.String(), Name: inst.Name, Node: Str(k.Instance, inst, "node"),
			Generation: Int(k.Instance, inst, "generation"), State: Str(k.Instance, inst, "state"),
			Failures: Int(k.Instance, inst, "failures"), BackoffMs: Int(k.Instance, inst, "backoff_ms"),
			BackoffUntil: Int(k.Instance, inst, "backoff_until"), Placement: Str(k.Instance, inst, "placement")}
		JSON(k.Instance, inst, "last_end", &in.LastEnd)
		if p, err := v.ObjectByID(ID(k.Instance, inst, "placement")); err == nil {
			in.PlacedAt = p.Index.String()
		}
		out.Instance = in
		if ev != nil {
			h := ev.Health(inst.ID, in.Generation)
			out.Ready = h.State
			if h.Node != "" {
				out.Health = &Health{Node: h.Node, Session: h.Session.String(), Seq: h.Seq, AgeMs: h.Age.Milliseconds(),
					ReadyForMs: h.Exec.ReadyForMs, State: h.Exec.State}
			}
			out.Flips = ev.Flips(inst.ID, flipWindow)
		}
	}
	if o, ok, err := CurrentOutcome(v, k, w); err != nil {
		return out, err
	} else if ok {
		oc := &Outcome{ID: o.ID.String(), Changeset: Str(k.Outcome, o, "changeset"), State: Str(k.Outcome, o, "state"),
			TargetRev: Str(k.Outcome, o, "target_rev"), Reason: Str(k.Outcome, o, "reason")}
		JSON(k.Outcome, o, "evidence", &oc.Evidence)
		out.Outcome = oc
	}
	return out, nil
}
