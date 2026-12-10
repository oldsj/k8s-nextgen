package evidence

import (
	"fmt"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

// Placement is where the store says an instance runs.
type Placement struct {
	OK         bool // the instance exists
	Node       string
	Generation int64
	Retiring   bool // its workload is retiring: reports count only toward stopping it
	Retired    bool // its workload is retired, or the instance is stopped or done
}

// Placed is one instance placed on a node at its current generation.
type Placed struct {
	Instance   ident.ID
	Generation int64
	Retiring   bool
}

// Placements is the store's side of counting, read once per report.
type Placements interface {
	Placement(instance ident.ID) Placement
	// Placed lists the instances placed on node, at their current generation, still to run.
	Placed(node string) []Placed
	// Told says whether the agent that sent the report had applied an assignment set carrying
	// this generation of the instance, so its absence from the report means the execution is
	// gone.
	Told(instance ident.ID, gen int64) bool
}

// Input is one report, after the registry checked rules 1 and 2: it came on the current
// session's connection, names that session, and is not a duplicate.
type Input struct {
	Node    string
	Session nodeproto.SessionNo
	Seq     uint64
	// TickAt is when the control plane sent the tick the report echoes; TickKnown is false for
	// an echo it no longer holds, which makes the report stale.
	TickAt     time.Time
	TickKnown  bool
	Executions []nodeproto.Execution
	// LossAll: every instance placed on the node and missing here is gone, as in the Hello of
	// an incarnation that takes the node over, which cannot hold the old one's executions.
	LossAll bool
	// Restarted: the node booted again since its last session (LossAll is set too).
	Restarted bool
}

// Accept applies the counting rules (plans/stage2.md, "Which reports count") to one report
// and returns the per-instance refusals for its Ack: E0102 for an instance placed on another
// node, E0106 for an unknown or retired one.
func (s *Store) Accept(in Input, p Placements) []nodeproto.ItemRefused {
	refused := []nodeproto.ItemRefused{}
	var changed []Change
	change := func(obs string, inst ident.ID) {
		changed = append(changed, Change{Observation: obs, Instance: inst, Node: in.Node, Session: in.Session, Seq: in.Seq})
	}
	now := time.Now()
	fresh := in.TickKnown && time.Since(in.TickAt) <= s.t.Fresh
	seen := map[ident.ID]bool{}

	s.mu.Lock()
	for _, e := range in.Executions {
		seen[e.Instance] = true
		pl := p.Placement(e.Instance)
		late := Late{Node: in.Node, Session: in.Session, Seq: in.Seq, Generation: e.Generation, State: e.State, At: now}
		switch {
		case !pl.OK || pl.Retired:
			refused = append(refused, nodeproto.ItemRefused{Instance: e.Instance, Code: "E0106",
				Message: fmt.Sprintf("instance %s is unknown, stopped or retired", e.Instance)})
			continue
		case pl.Node != in.Node:
			refused = append(refused, nodeproto.ItemRefused{Instance: e.Instance, Code: "E0102",
				Message: fmt.Sprintf("instance %s is not placed on node %s", e.Instance, in.Node)})
			continue
		case e.Generation != pl.Generation:
			late.Code = "E0103"
			s.addLate(e.Instance, late)
			continue
		}
		r := s.recs[e.Instance]
		if r == nil || r.gen != e.Generation {
			r = &rec{gen: e.Generation}
			s.recs[e.Instance] = r
		}
		ended := e.State == "exited" || e.State == "failed" || e.State == "stopped"
		if pl.Retiring {
			// Rule 5: only toward stopping.
			if ended && r.end == nil {
				r.end = &End{Generation: e.Generation, Exec: e, Node: in.Node, Session: in.Session, Seq: in.Seq}
				change("instance.execution", e.Instance)
			} else if !ended {
				late.Code = "E0105"
				s.addLate(e.Instance, late)
			}
			continue
		}
		// Rule 7: events count once, fresh or not.
		if ended && r.end == nil {
			r.end = &End{Generation: e.Generation, Exec: e, Node: in.Node, Session: in.Session, Seq: in.Seq}
			change("instance.execution", e.Instance)
		}
		// Rule 6: only a fresh report judges current state.
		if !fresh {
			late.Code = "E0104"
			s.addLate(e.Instance, late)
			continue
		}
		ready := e.State == "running" && e.Ready
		if r.has && ready != r.ready {
			s.flips[e.Instance] = append(trim(s.flips[e.Instance], s.t.FlipWindow), now)
		}
		// A change of state, not a repeat (ADR 0030): the first fresh report of the generation,
		// one whose readiness, state or execution differs from the last, or the first after a
		// gap so long that the last one no longer judged anything (Health read unknown).
		key := execKey(e)
		if !r.has || r.key != key || r.stale {
			change("instance.readiness", e.Instance)
		}
		r.has, r.ready, r.node, r.sess, r.seq, r.exec, r.tickAt, r.key = true, ready, in.Node, in.Session, in.Seq, e, in.TickAt, key
		s.fresh(e.Instance, r, in.TickAt)
	}
	// Executions missing from the full inventory.
	for _, pl := range p.Placed(in.Node) {
		if seen[pl.Instance] || !(in.LossAll || p.Told(pl.Instance, pl.Generation)) {
			continue
		}
		r := s.recs[pl.Instance]
		if r == nil || r.gen != pl.Generation {
			r = &rec{gen: pl.Generation}
			s.recs[pl.Instance] = r
		}
		if r.end != nil {
			continue
		}
		end := &End{Generation: pl.Generation, Lost: !pl.Retiring, Dropped: !pl.Retiring && !in.LossAll, Restarted: in.Restarted, Node: in.Node, Session: in.Session, Seq: in.Seq,
			Exec: nodeproto.Execution{Instance: pl.Instance, Generation: pl.Generation, State: "stopped"}}
		r.end = end
		change("instance.execution", pl.Instance)
	}
	s.mu.Unlock()
	s.changed(changed)
	return refused
}

func trim(ts []time.Time, window time.Duration) []time.Time {
	i := 0
	for i < len(ts) && time.Since(ts[i]) > window {
		i++
	}
	return ts[i:]
}
