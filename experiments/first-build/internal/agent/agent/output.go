//go:build linux

package agent

import (
	"fmt"
	"io"

	"github.com/oldsj/k8s-nextgen/internal/agent/outlog"
	"github.com/oldsj/k8s-nextgen/internal/agent/state"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

// outputInFlight is how many output requests the agent answers at once; one more is refused
// at once, and the control plane may ask again. Twice the control plane's own bound for a
// session (session.outputInFlight), so a control plane that keeps its bound is not refused: a
// request it gave up on may still be answering here.
const outputInFlight = 16

// output answers one output request (plans/home-cluster.md, 1.1) on its own goroutine, so the
// session loop goes on: each part is one frame, sent between the session's reports. It reads
// only the execution's directory, and writes nothing on the node.
func (ag *Agent) output(c *nodeproto.Conn, q *nodeproto.OutputRequest) {
	if ag.outputs.Add(1) > outputInFlight {
		ag.outputs.Add(-1)
		c.Send(nodeproto.Msg{Output: &nodeproto.Output{ID: q.ID, Last: true,
			Error: fmt.Sprintf("the node is answering %d output requests, the most it answers at once; retry", outputInFlight)}})
		return
	}
	go func() {
		defer ag.outputs.Add(-1)
		ag.answer(c, q)
	}()
}

func (ag *Agent) answer(c *nodeproto.Conn, q *nodeproto.OutputRequest) {
	refuse := func(format string, a ...any) {
		c.Send(nodeproto.Msg{Output: &nodeproto.Output{ID: q.ID, Last: true, Error: fmt.Sprintf(format, a...)}})
	}
	if q.Size <= 0 || q.Size > nodeproto.OutputMax {
		refuse("an output request asks for 1 to %d bytes, not %d", nodeproto.OutputMax, q.Size)
		return
	}
	id := ExecID(q.Instance, q.Generation)
	dir := ag.d.ExecDir(id)
	r, _ := state.ReadRecord(dir)
	if r == nil || r.Instance != q.Instance.String() {
		// An execution being prepared has no record for a moment: no output yet.
		ag.mu.Lock()
		x := ag.execs[q.Instance]
		current := x != nil && x.a.Generation == q.Generation && !x.ended
		ag.mu.Unlock()
		if current {
			c.Send(nodeproto.Msg{Output: &nodeproto.Output{ID: q.ID, Last: true}})
			return
		}
		refuse("this node holds no output of instance %s generation %d: it did not run here, or its directory was removed (the node keeps the last %d ended generations of an instance)",
			q.Instance, q.Generation, keepEnded)
		return
	}
	// Whether it ended is read before the bytes: an execution that has ended has its whole
	// output in its log, cut, so an answer that says ended holds the end.
	ended := r.Phase == state.Ended
	rd, err := outlog.Open(dir, q.Cursor, q.FromEnd, q.Size)
	if err != nil {
		refuse("reading the output of %s: %v", id, err)
		return
	}
	defer rd.Close()
	buf := make([]byte, nodeproto.OutputPart)
	for first := true; ; first = false {
		n, err := io.ReadFull(rd, buf)
		last := err != nil
		p := nodeproto.Output{ID: q.ID, Data: buf[:n], Last: last}
		if first {
			p.Lost = rd.Lost // before any data: where the reader's gap is
		}
		if last {
			p.Next, p.Held, p.Ended = rd.Cursor(), rd.Held, ended
			if err != io.EOF && err != io.ErrUnexpectedEOF {
				p.Error = fmt.Sprintf("reading the output of %s: %v", id, err)
			}
		}
		if c.Send(nodeproto.Msg{Output: &p}) != nil || last {
			return
		}
	}
}
