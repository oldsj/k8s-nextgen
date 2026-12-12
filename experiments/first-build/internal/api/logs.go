package api

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"strconv"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/session"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// GET /v1/logs (plans/home-cluster.md, 1.1): a workload's output, read from its node over the
// node's open session. Nothing of it is stored, and the read writes nothing: the workload and
// its instance are read from one view, closed before the node is asked. The answer is ndjson,
// one LogsFrame a line: the head, then the output's parts as the node sends them, then what the
// read came to, or an end or an error. One request reads at most nodeproto.OutputMax bytes;
// a follow reads again from where the last read ended until the generation ends.
const (
	// followPoll is how often a follow asks the node for what came since.
	followPoll = 500 * time.Millisecond
	// frameWrite is how long one frame may take to reach the caller: a reader slower than that
	// loses its read or follow. The node's session never waits for it (session.Output).
	frameWrite = 10 * time.Second
	// busyWait is how long a read or a follow asks again, every followPoll, while the node's
	// session has no room for it (session.Busy), before it ends with that answer.
	busyWait = 10 * time.Second
)

// LogsFrame is one line of GET /v1/logs's answer. Exactly one field is set.
type LogsFrame struct {
	Head  *LogsHead `json:"head,omitempty"`
	Data  []byte    `json:"data,omitempty"`
	Read  *LogsRead `json:"read,omitempty"`
	End   string    `json:"end,omitempty"`   // why a follow ended
	Error string    `json:"error,omitempty"` // why the read ended before its end
}

// LogsHead says whose output follows, read from the store before the node is asked.
type LogsHead struct {
	Workload   string `json:"workload"`
	Tenant     string `json:"tenant"`
	Instance   string `json:"instance"`
	Node       string `json:"node"`
	Generation int64  `json:"generation"` // the generation read
	Current    int64  `json:"current"`    // the instance's generation now
	State      string `json:"state"`      // the instance's state now
	Hold       string `json:"hold,omitempty"`
	// Away is set when the node cannot be asked: no open session, or an agent whose protocol
	// carries no output. Diagnosis and Output then say what the control plane knows.
	Away      string   `json:"away,omitempty"`
	Now       string   `json:"now,omitempty"` // the view's line for the workload now
	Diagnosis []string `json:"diagnosis,omitempty"`
	Output    []string `json:"output,omitempty"` // the last lines the node reported, from evidence
}

// LogsRead is what one read came to: the bytes it carried, how many the node holds for the
// generation, whether the generation had ended, and the cursor after the last byte. In a
// follow, a LogsRead with Lost alone comes before the data of a read whose cursor the node no
// longer held: Lost bytes are missing between the data before it and the data after it.
type LogsRead struct {
	Bytes int64  `json:"bytes"`
	Held  int64  `json:"held"`
	Ended bool   `json:"ended"`
	Lost  int64  `json:"lost,omitempty"`
	Next  string `json:"next"`
}

func (s *Server) logs(w http.ResponseWriter, r *http.Request, p authz.Principal) error {
	q := r.URL.Query()
	tenant, name := q.Get("tenant"), q.Get("name")
	if tenant == "" || name == "" {
		return bad("tenant and name are required")
	}
	size := int64(nodeproto.OutputMax)
	if x := q.Get("size"); x != "" {
		n, err := strconv.ParseInt(x, 10, 64)
		if err != nil || n <= 0 || n > nodeproto.OutputMax {
			return bad("size is 1 to %d bytes, the most one request reads, not %q", nodeproto.OutputMax, x)
		}
		size = n
	}
	var gen int64
	if x := q.Get("generation"); x != "" {
		n, err := strconv.ParseInt(x, 10, 64)
		if err != nil || n <= 0 {
			return bad("generation %q is not a generation", x)
		}
		gen = n
	}
	follow := q.Get("follow") == "true"

	head, wid, err := s.logsHead(r, tenant, name, gen)
	if err != nil {
		return err
	}
	// The caller: a person, else the token. It holds one follow per workload and its share of
	// a node's reads (session.Output).
	caller := p.ID.String()
	if !p.PersonID.IsZero() {
		caller = p.PersonID.String()
	}
	if follow {
		key := caller + "/" + wid.String()
		s.followMu.Lock()
		if s.follows[key] {
			s.followMu.Unlock()
			writeErr(w, http.StatusConflict, "this person already follows this workload's output: one follow per person and workload")
			return nil
		}
		if s.follows == nil {
			s.follows = map[string]bool{}
		}
		s.follows[key] = true
		s.followMu.Unlock()
		defer func() {
			s.followMu.Lock()
			delete(s.follows, key)
			s.followMu.Unlock()
		}()
	}

	w.Header().Set("Content-Type", "application/x-ndjson")
	rc := http.NewResponseController(w)
	enc := json.NewEncoder(w)
	send := func(f LogsFrame) error {
		rc.SetWriteDeadline(time.Now().Add(frameWrite))
		if err := enc.Encode(f); err != nil {
			return err
		}
		return rc.Flush()
	}
	if head.Instance == "" || head.Node == "" {
		if head.Away == "" {
			head.Away = "the workload has no instance on a node"
		}
	}
	// The node is asked before the head goes out: whether it can be asked is part of the head.
	inst, _ := ident.Parse(head.Instance)
	req := nodeproto.OutputRequest{Instance: inst, Generation: head.Generation, FromEnd: true, Size: size}
	var last nodeproto.Output
	var got int64
	headSent := false
	each := func(o nodeproto.Output) error {
		if !headSent {
			headSent = true
			if err := send(LogsFrame{Head: &head}); err != nil {
				return err
			}
		}
		if o.Lost > 0 { // the node's first part, before its data
			if err := send(LogsFrame{Read: &LogsRead{Lost: o.Lost}}); err != nil {
				return err
			}
		}
		if len(o.Data) > 0 {
			got += int64(len(o.Data))
			if err := send(LogsFrame{Data: o.Data}); err != nil {
				return err
			}
		}
		if o.Last {
			last = o
		}
		return nil
	}
	// A node whose session has no room for this caller's read is asked again, within busyWait.
	read := func() error {
		got, last = 0, nodeproto.Output{}
		deadline := time.Now().Add(busyWait)
		for {
			err := s.Nodes.Output(r.Context(), head.Node, caller, req, each)
			var busy *session.Busy
			if !errors.As(err, &busy) || time.Now().After(deadline) {
				return err
			}
			select {
			case <-r.Context().Done():
				return r.Context().Err()
			case <-time.After(followPoll):
			}
		}
	}
	var rerr error
	if head.Away == "" {
		rerr = read()
		var old *session.OldAgent
		switch {
		case errors.Is(rerr, session.ErrAway):
			head.Away = fmt.Sprintf("node %s is away: it has no open session with the control plane", head.Node)
			rerr = nil
		case errors.As(rerr, &old):
			head.Away = fmt.Sprintf("node %s cannot be asked: %v", head.Node, old)
			rerr = nil
		}
	}
	if !headSent {
		headSent = true
		if err := send(LogsFrame{Head: &head}); err != nil {
			return nil
		}
	}
	if head.Away != "" {
		return nil
	}
	if rerr != nil {
		send(LogsFrame{Error: rerr.Error()})
		return nil
	}
	if last.Error != "" {
		send(LogsFrame{Error: "the node: " + last.Error})
		return nil
	}
	report := func() error {
		return send(LogsFrame{Read: &LogsRead{Bytes: got, Held: last.Held, Ended: last.Ended, Next: last.Next}})
	}
	if err := report(); err != nil || !follow {
		return nil
	}

	// The follow: from where the last read ended, until the generation ends, the workload is
	// deleted, the node goes away, or the caller leaves.
	t := time.NewTicker(followPoll)
	defer t.Stop()
	deleted := ""
	for {
		full := got == size
		ended := last.Ended && !full
		switch {
		case ended:
			why := fmt.Sprintf("generation %d ended", head.Generation)
			if deleted == "" {
				deleted = s.logsDeleted(r, wid) // the node may tell the end before the store is read
			}
			if deleted != "" {
				why += "; " + deleted
			} else if h := s.logsHold(r, wid); h != "" {
				why += "; the workload is held: " + h
			}
			send(LogsFrame{End: why})
			return nil
		case deleted != "" && !full:
			send(LogsFrame{End: deleted + "; generation " + strconv.FormatInt(head.Generation, 10) + "'s output ends here"})
			return nil
		}
		if !full {
			select {
			case <-r.Context().Done():
				return nil
			case <-t.C:
			}
			deleted = s.logsDeleted(r, wid)
		}
		req.Cursor, req.FromEnd = last.Next, false
		if req.Cursor == "" {
			req.FromEnd = false // nothing yet: from the oldest byte the node holds
		}
		if err := read(); err != nil {
			if errors.Is(err, session.ErrAway) {
				send(LogsFrame{End: fmt.Sprintf("node %s went away: its session closed", head.Node)})
			} else if r.Context().Err() == nil {
				send(LogsFrame{Error: err.Error()})
			}
			return nil
		}
		if last.Error != "" {
			send(LogsFrame{Error: "the node: " + last.Error})
			return nil
		}
	}
}

// logsHead reads the workload and its instance, and decides the node and the generation.
func (s *Server) logsHead(r *http.Request, tenant, name string, gen int64) (LogsHead, ident.ID, error) {
	v, err := s.read(r)
	if err != nil {
		return LogsHead{}, ident.ID{}, err
	}
	defer v.Close()
	t, kr, err := kindIn(v, tenant, "workload")
	if err != nil {
		return LogsHead{}, ident.ID{}, hide(r, true, err)
	}
	// Another tenant's workload and a missing one get the same answer, before any node is
	// asked: the answer names no line of output.
	if ok, err := mayRead(v, r, t.ID); err != nil || !ok {
		return LogsHead{}, ident.ID{}, hide(r, true, orElse(err, store.ErrNotFound))
	}
	o, err := v.Object(t.ID, kr.Kind, name)
	if err != nil {
		return LogsHead{}, ident.ID{}, hide(r, false, fmt.Errorf("workload %s in %s: %w", name, t.Path, err))
	}
	k, err := view.LoadKinds(v)
	if err != nil {
		return LogsHead{}, ident.ID{}, err
	}
	wv, err := view.BuildWorkload(v, k, s.live(), o)
	if err != nil {
		return LogsHead{}, ident.ID{}, err
	}
	h := LogsHead{Workload: name, Tenant: t.Path, Output: wv.Output, Now: wv.Now}
	if wv.Instance != nil {
		h.Instance, h.Node, h.Current, h.State = wv.Instance.ID, wv.Instance.Node, wv.Instance.Generation, wv.Instance.State
		h.Generation = wv.Instance.Generation
	}
	if gen > 0 {
		h.Generation = gen
	}
	if wv.Hold != nil {
		h.Hold = wv.Hold.Line()
	}
	if d := wv.Diagnosis; d != nil {
		h.Diagnosis = append([]string{d.Line}, d.More...)
	}
	return h, o.ID, nil
}

// logsDeleted says how the workload was deleted, or "" while it is live.
func (s *Server) logsDeleted(r *http.Request, id ident.ID) string {
	v, err := s.read(r)
	if err != nil {
		return ""
	}
	defer v.Close()
	o, err := v.ObjectByID(id)
	switch {
	case errors.Is(err, store.ErrNotFound):
		return "the workload was deleted"
	case err != nil || o.State == store.Live:
		return ""
	}
	return fmt.Sprintf("the workload was deleted at revision %s", o.Rev)
}

// logsHold is the workload's hold in words, or "".
func (s *Server) logsHold(r *http.Request, id ident.ID) string {
	v, err := s.read(r)
	if err != nil {
		return ""
	}
	defer v.Close()
	o, err := v.ObjectByID(id)
	if err != nil {
		return ""
	}
	k, err := view.LoadKinds(v)
	if err != nil {
		return ""
	}
	h, ok, err := view.HoldOf(v, k, o)
	if err != nil || !ok {
		return ""
	}
	return h.Line()
}

// LogsQuery is a GET /v1/logs request.
type LogsQuery struct {
	Tenant, Name string
	Generation   int64
	Size         int64
	Follow       bool
}

// Logs reads a workload's output, calling f with each frame until the answer ends or f
// returns false.
func (c *Client) Logs(ctx context.Context, lq LogsQuery, f func(LogsFrame) bool) error {
	q := url.Values{"tenant": {lq.Tenant}, "name": {lq.Name}}
	if lq.Generation > 0 {
		q.Set("generation", strconv.FormatInt(lq.Generation, 10))
	}
	if lq.Size > 0 {
		q.Set("size", strconv.FormatInt(lq.Size, 10))
	}
	if lq.Follow {
		q.Set("follow", "true")
	}
	resp, err := c.do(ctx, http.MethodGet, "/v1/logs", q, nil)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	sc := bufio.NewScanner(resp.Body)
	// A part is at most 64 KiB, so a frame of it in base64 under 100 KiB.
	sc.Buffer(make([]byte, 128<<10), 1<<20)
	for sc.Scan() {
		var fr LogsFrame
		if err := json.Unmarshal(sc.Bytes(), &fr); err != nil {
			return err
		}
		if !f(fr) {
			return nil
		}
	}
	if err := sc.Err(); err != nil && ctx.Err() == nil {
		return fmt.Errorf("%w: %v", ErrConnection, err)
	}
	return nil
}
