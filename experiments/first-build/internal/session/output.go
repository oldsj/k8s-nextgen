package session

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// An execution's output, read from its node over the open session (plans/home-cluster.md,
// 1.1). Nothing of it is stored: it passes from the node's parts to the caller's function and
// is dropped. What the control plane holds for one request is bounded by the request's size,
// not by the output's: at most outputParts parts wait for a caller, and a caller that does not
// take them in time loses its request, never the session.
const (
	// outputInFlight is how many output requests one node's session carries at once, and
	// outputPerCaller how many of them one caller (a person, else a token) may hold, so one
	// caller's slow reads cannot take a node's reads from everyone else.
	outputInFlight  = 8
	outputPerCaller = 2
	// outputParts is how many parts of one request may wait for its caller: an answer of
	// nodeproto.OutputMax is OutputMax/OutputPart parts, and one more for a last part without
	// data. The session's reader never waits for a caller: a part that finds the queue full ends
	// the request.
	outputParts = nodeproto.OutputMax/nodeproto.OutputPart + 1
	// outputWait is how long the node has to answer a request whole, not counting the time
	// spent writing to the caller: parts that carry no bytes do not extend it.
	outputWait = 10 * time.Second
)

// ErrAway is returned when the node has no open connection: its agent is stopped, or the
// network between them is down.
var ErrAway = errors.New("the node has no open session")

// Busy is returned when the session carries as many requests as it may, or the caller holds
// its share of them. Nothing was asked of the node; the caller may ask again.
type Busy struct{ Node, Why string }

func (e *Busy) Error() string { return fmt.Sprintf("node %s %s; retry", e.Node, e.Why) }

// OldAgent is returned when the node's agent speaks a protocol version that carries no output.
type OldAgent struct{ Version int }

func (e *OldAgent) Error() string {
	return fmt.Sprintf("the node's agent speaks node protocol version %d, which carries no output; output is read from version %d, an agent of this release",
		e.Version, nodeproto.OutputSince)
}

// outputHeld counts n more bytes of output held in parts waiting for their callers, and keeps
// the peak.
func (r *Registry) outputHeld(n int64) {
	h := r.outHeld.Add(n)
	for {
		p := r.outPeak.Load()
		if h <= p || r.outPeak.CompareAndSwap(p, h) {
			return
		}
	}
}

// Figures are the registry's figures for status.
func (r *Registry) Figures() []store.Figure {
	return []store.Figure{{Name: "output_requests", Value: r.outReqs.Load()},
		{Name: "output_bytes_peak", Value: r.outPeak.Load()}}
}

// Output asks node for part of one execution's output for caller (a person, else a token) and
// calls each with every part, in order, until the last. q.ID is set here. It returns ErrAway
// when the node has no open connection, *OldAgent when its agent carries no output, *Busy when
// the session or the caller has no room for another request, and an error when the node does
// not answer whole within outputWait, the connection ends, ctx ends, or each returns one. The
// node's own refusal (Output.Error) comes as a last part, not as an error.
func (r *Registry) Output(ctx context.Context, node, caller string, q nodeproto.OutputRequest, each func(nodeproto.Output) error) error {
	if q.Size <= 0 || q.Size > nodeproto.OutputMax {
		return fmt.Errorf("an output request asks for 1 to %d bytes, not %d", nodeproto.OutputMax, q.Size)
	}
	if len(q.Cursor) > nodeproto.CursorMax {
		return fmt.Errorf("a cursor of %d bytes, over %d", len(q.Cursor), nodeproto.CursorMax)
	}
	r.mu.Lock()
	n := r.nodes[node]
	if n == nil || n.cur == nil || n.cur.closed {
		r.mu.Unlock()
		return ErrAway
	}
	c := n.cur
	if c.protocol < nodeproto.OutputSince {
		r.mu.Unlock()
		return &OldAgent{Version: c.protocol}
	}
	if len(c.reqs) >= outputInFlight {
		r.mu.Unlock()
		return &Busy{node, fmt.Sprintf("is answering %d output requests, the most one session carries", outputInFlight)}
	}
	if c.callers[caller] >= outputPerCaller {
		r.mu.Unlock()
		return &Busy{node, fmt.Sprintf("is answering %d output requests of this caller, the most one caller has at once", outputPerCaller)}
	}
	if c.callers == nil {
		c.callers = map[string]int{}
	}
	c.callers[caller]++
	c.lastReq++
	q.ID = c.lastReq
	parts := make(chan nodeproto.Output, outputParts)
	c.reqs[q.ID] = parts
	r.mu.Unlock()
	defer func() {
		r.mu.Lock()
		delete(c.reqs, q.ID)
		if c.callers[caller]--; c.callers[caller] <= 0 {
			delete(c.callers, caller)
		}
		r.mu.Unlock()
		// Parts that arrived for nobody: dropped, and no longer held.
		for {
			select {
			case p, ok := <-parts:
				if !ok {
					return
				}
				r.outputHeld(-int64(len(p.Data)))
			default:
				return
			}
		}
	}()
	r.outReqs.Add(1)
	if err := c.nc.Send(nodeproto.Msg{OutputRequest: &q}); err != nil {
		r.close(n, c, false)
		return ErrAway
	}
	// One deadline for the whole answer. Parts that carry no bytes do not extend it, and each
	// writes nothing for them after the head. The time each spends writing to the caller is
	// added back, so a slow caller, whose parts wait in the queue meanwhile, does not spend it.
	deadline := time.Now().Add(outputWait)
	t := time.NewTimer(outputWait)
	defer t.Stop()
	var got int64
	for first := true; ; first = false {
		t.Reset(time.Until(deadline)) // since Go 1.23 a reset timer holds no stale tick
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-c.done:
			return fmt.Errorf("node %s's connection ended during the read", node)
		case <-t.C:
			return fmt.Errorf("node %s did not answer the read whole within %s", node, secs(outputWait))
		case p, ok := <-parts:
			if !ok {
				return fmt.Errorf("the read of node %s's output did not keep up with its parts, and was ended", node)
			}
			r.outputHeld(-int64(len(p.Data)))
			got += int64(len(p.Data))
			switch {
			case !p.Last && time.Now().After(deadline):
				return fmt.Errorf("node %s did not answer the read whole within %s", node, secs(outputWait))
			case got > q.Size:
				return fmt.Errorf("node %s sent %d bytes for a request of %d", node, got, q.Size)
			case len(p.Next) > nodeproto.CursorMax:
				return fmt.Errorf("node %s gave a cursor of %d bytes, over %d", node, len(p.Next), nodeproto.CursorMax)
			case p.Lost < 0:
				return fmt.Errorf("node %s says %d bytes were lost", node, p.Lost)
			case p.Lost > 0 && !first:
				return fmt.Errorf("node %s says bytes were lost in a part that is not its first", node)
			}
			began := time.Now()
			if err := each(p); err != nil {
				return err
			}
			deadline = deadline.Add(time.Since(began))
			if p.Last {
				return nil
			}
		}
	}
}

// output hands one part to the request it answers. It never waits: a part for no request (one
// that ended) is dropped, and a part that finds its request's queue full ends the request.
func (r *Registry) output(c *conn, p *nodeproto.Output) {
	if len(p.Data) > nodeproto.OutputPart {
		r.logf("session %s: an output part of %d bytes, over %d; dropped, and its request ended", c.sess, len(p.Data), nodeproto.OutputPart)
		p = &nodeproto.Output{ID: p.ID, Last: true, Error: "the node sent a part over the limit"}
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	ch, ok := c.reqs[p.ID]
	if !ok {
		return
	}
	select {
	case ch <- *p:
		r.outputHeld(int64(len(p.Data)))
	default:
		delete(c.reqs, p.ID)
		close(ch)
	}
}
