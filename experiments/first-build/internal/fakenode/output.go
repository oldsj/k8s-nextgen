package fakenode

import (
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

// The output a fake node holds for an execution, as the agent holds it: the last 8 MiB while it
// runs (log and log.1 under the supervisor's 4 MiB rotation), the last MiB once it has ended.
const (
	heldRunning = 8 * mib
	heldEnded   = 1 * mib
)

// fakeLog is an execution's output, a pure function of its record at a time, so it is never
// held whole: a first line naming the instance and its generation, the lines the execution
// reports, and the lines print:D and bulk:M generate, each of a fixed width so any byte of
// them is computed alone.
type fakeLog struct {
	head  string
	n     int64 // generated lines
	width int64
	line  func(i int64) string // the i-th generated line, 0-based, width bytes
	tail  string
}

func (l fakeLog) size() int64 { return int64(len(l.head)) + l.n*l.width + int64(len(l.tail)) }

// read gives bytes [off, end).
func (l fakeLog) read(off, end int64) []byte {
	out := make([]byte, 0, end-off)
	h := int64(len(l.head))
	g := h + l.n*l.width
	for p := off; p < end; {
		switch {
		case p < h:
			k := min(end, h)
			out = append(out, l.head[p:k]...)
			p = k
		case p < g:
			i := (p - h) / l.width
			s := l.line(i)
			from := (p - h) % l.width
			k := min(int64(len(s)), from+end-p)
			out = append(out, s[from:k]...)
			p += k - from
		default:
			k := end - g
			out = append(out, l.tail[p-g:k]...)
			p = end
		}
	}
	return out
}

// logOf is the output of r at now, with its execution as eval gives it.
func (c evalCtx) logOf(r *record, now time.Time) (fakeLog, nodeproto.Execution) {
	e := c.eval(r, now)
	a := r.Assignment
	l := fakeLog{head: fmt.Sprintf("fake node: instance %s generation %d\n", a.Name, a.Generation), width: 1}
	b, err := ParseBehaviour(r.Behaviour)
	if err != nil || (b.Kind != "print" && b.Kind != "bulk") || e.State == "pulling" || e.State == "failed" {
		if len(e.Output) > 0 {
			l.head += strings.Join(e.Output, "\n") + "\n"
		}
		return l, e
	}
	l.head += "started " + process(a) + "\n"
	up := time.Duration(e.UpMs) * time.Millisecond
	switch b.Kind {
	case "print":
		// "line N" every D of the process's time, N from 1.
		l.n, l.width = int64(up/b.D), 16
		l.line = func(i int64) string { return fmt.Sprintf("line %010d\n", i+1) }
	case "bulk":
		// M MiB of 64-byte lines, written as the process starts.
		l.n, l.width = b.MiB*mib/64, 64
		l.line = func(i int64) string { return fmt.Sprintf("bulk %010d %s\n", i, strings.Repeat("x", 47)) }
	}
	switch {
	case e.State == "stopped":
		l.tail = "stopped by the node\n"
	case e.Exit != nil:
		l.tail = fmt.Sprintf("exited with code %d\n", e.Exit.Code)
	}
	return l, e
}

// keepEnded is how many ended executions of one instance a fake node keeps, as the agent keeps
// their directories.
const keepEnded = 3

// keepEnded keeps r among its instance's ended executions, stopped at now if it still ran, and
// drops the oldest past keepEnded.
func (n *Node) keepEnded(r *record, now time.Time) {
	e := n.ctx().eval(r, now)
	if r.StoppedAt == nil && (e.State == "running" || e.State == "pulling") {
		t := now
		r.StoppedAt = &t
	}
	r.Assignment = withoutValues(r.Assignment) // a state file of an earlier binary may hold them
	n.st.Ended = append(n.st.Ended, r)
	count := 0
	for i := len(n.st.Ended) - 1; i >= 0; i-- {
		if n.st.Ended[i].Assignment.Instance != r.Assignment.Instance {
			continue
		}
		if count++; count > keepEnded {
			n.st.Ended = append(n.st.Ended[:i], n.st.Ended[i+1:]...)
		}
	}
}

// Output answers an output request from the execution's output at now: the parts, each at
// most nodeproto.OutputPart bytes, the last marked. A cursor is a byte offset in the output.
func (n *Node) Output(q nodeproto.OutputRequest, now time.Time) []nodeproto.Output {
	refuse := func(format string, a ...any) []nodeproto.Output {
		return []nodeproto.Output{{ID: q.ID, Last: true, Error: fmt.Sprintf(format, a...)}}
	}
	if q.Size <= 0 || q.Size > nodeproto.OutputMax {
		return refuse("an output request asks for 1 to %d bytes, not %d", nodeproto.OutputMax, q.Size)
	}
	n.readControl()
	var r *record
	ended := false
	for _, x := range n.st.Instances {
		if x.Assignment.Instance == q.Instance && x.Assignment.Generation == q.Generation {
			r = x
		}
	}
	for _, x := range n.st.Ended {
		if x.Assignment.Instance == q.Instance && x.Assignment.Generation == q.Generation && r == nil {
			r, ended = x, true
		}
	}
	if r == nil {
		return refuse("this fake node holds no output of instance %s generation %d", q.Instance, q.Generation)
	}
	l, e := n.ctx().logOf(r, now)
	ended = ended || e.State == "exited" || e.State == "failed" || e.State == "stopped"
	size := l.size()
	held := min(size, int64(heldRunning))
	if ended {
		held = min(size, int64(heldEnded))
	}
	start := size - held
	pos, lost := start, int64(0)
	switch {
	case q.FromEnd:
		pos = max(start, size-q.Size)
	case q.Cursor != "":
		c, err := strconv.ParseInt(q.Cursor, 10, 64)
		if err != nil || c < 0 {
			return refuse("cursor %q is not a byte offset", q.Cursor)
		}
		pos, lost = max(start, min(c, size)), max(0, start-c)
	}
	end := min(size, pos+q.Size)
	data := l.read(pos, end)
	var out []nodeproto.Output
	for len(data) > nodeproto.OutputPart {
		out = append(out, nodeproto.Output{ID: q.ID, Data: data[:nodeproto.OutputPart]})
		data = data[nodeproto.OutputPart:]
	}
	out = append(out, nodeproto.Output{ID: q.ID, Data: data, Last: true, Next: strconv.FormatInt(end, 10),
		Held: held, Ended: ended})
	out[0].Lost = lost // in the first part, before any data
	return out
}
